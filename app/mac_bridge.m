// Thin native macOS AppKit / IOKit / kqueue / ServiceManagement / AppleEvents / GCD bridge for Awake.app.
// Handles NSStatusItem, native NSMenu (with live refresh on open), IOPMrootDomain notifications,
// ~/.cache/awake kqueue watching, NSWorkspace sleep/wake hooks, host-app AppIntent execution,
// single serial GCD background worker, Launch at Login, and tagged self-pipe wakeups.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <ServiceManagement/ServiceManagement.h>

#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// Provided by ../cli/sys_mac.m (linked via the `awake` package dep).
extern void awake_sys_lock_screen(void);
extern void awake_sys_reload_controls_inproc(void);
extern int32_t awake_sys_is_trusted_exec(const uint8_t *path_bytes, uint64_t path_len, int32_t allow_symlink);
extern uint64_t awake_sys_home_dir(uint8_t *out_buf, uint64_t out_cap);
extern int32_t awake_sys_sleep_disabled(void);
extern int32_t awake_sys_set_clamshell_disabled(int32_t disabled);
extern int32_t awake_sys_lid_closed(void);
extern int32_t awake_sys_battery_telemetry(int32_t *out_vals, uint64_t out_cap);
extern int64_t awake_sys_epoch_secs(void);
extern int32_t awake_sys_pid_alive(int32_t pid);
extern int32_t awake_sys_is_caffeinate_pid(int32_t pid);
extern int32_t awake_sys_file_exists_regular(const uint8_t *path_bytes, uint64_t path_len);
extern int64_t awake_sys_read_file_safe(const uint8_t *path_bytes, uint64_t path_len, uint8_t *out_buf, uint64_t out_cap);

enum {
    AWAKE_CMD_NONE = 0,
    AWAKE_CMD_CHECK = 1,
    AWAKE_CMD_DID_WAKE = 2,
    AWAKE_CMD_WILL_SLEEP = 3,
    AWAKE_CMD_OPEN_WELCOME = 4,
    AWAKE_CMD_SET_ON_INDEF = 5,
    AWAKE_CMD_SET_ON_30M = 6,
    AWAKE_CMD_SET_ON_1H = 7,
    AWAKE_CMD_SET_ON_2H = 8,
    AWAKE_CMD_SET_ON_4H = 9,
    AWAKE_CMD_SET_OFF = 10,
    AWAKE_CMD_SETUP_SUDO = 11,
    AWAKE_CMD_INSTALL_CLI = 12,
    AWAKE_CMD_TOGGLE_LOGIN = 13,
    AWAKE_CMD_HIDE_MENUBAR = 14,
    AWAKE_CMD_QUIT = 15,
    AWAKE_CMD_MAYBE_WELCOME = 16,
    AWAKE_CMD_REFRESH_HIDDEN = 17,
};

enum {
    AWAKE_JOB_CHECK = 1,
    AWAKE_JOB_SET_AWAKE_ON = 2,
    AWAKE_JOB_SET_AWAKE_OFF = 3,
    AWAKE_JOB_SETUP_SUDO = 4,
    AWAKE_JOB_INSTALL_CLI = 5,
    AWAKE_JOB_TOGGLE_LOGIN = 6,
    AWAKE_JOB_RUN_SLEEP_HOOK = 7,
    AWAKE_JOB_RESUME_WATCHER = 8,
};

enum {
    AWAKE_OP_DONE_NONE = 0,
    AWAKE_OP_DONE_SUDO = 1,
    AWAKE_OP_DONE_SET_AWAKE = 2,
};

enum {
    AWAKE_LAUNCH_LOCK = 1,
    AWAKE_LAUNCH_RELOAD = 2,
    AWAKE_LAUNCH_VERSION = 4,
    AWAKE_LAUNCH_HELP = 8,
    AWAKE_LAUNCH_WELCOME = 16,
};

static const short kAwakeWakeEventSubtype = 0x4157;       // 'AW'
static const NSInteger kAwakeWakeEventMagic = 0x41574B45; // 'AWKE'

#define CMD_Q_CAP 64
#define SNAP_Q_CAP 32

typedef struct {
    bool is_on;
    bool is_stale;
    bool paused_orphan;
    bool lid_closed;
    bool has_battery;
    bool on_ac;
    int32_t batt_pct;
    int32_t temp_c;
    bool sudo_ready;
    bool cli_ready;
    bool launch_at_login;
    int32_t op_done;
    bool intent_busy;
    char rem[64];
    char paused[256];
    char last_stop[256];
} AwakeSnap;

static pthread_mutex_t g_cmd_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_cmd_q[CMD_Q_CAP];
static int g_cmd_head = 0;
static int g_cmd_tail = 0;

static pthread_mutex_t g_snap_mu = PTHREAD_MUTEX_INITIALIZER;
static AwakeSnap g_snap_q[SNAP_Q_CAP];
static int g_snap_head = 0;
static int g_snap_tail = 0;

static _Atomic int g_wake_r = -1;
static _Atomic int g_wake_w = -1;
static _Atomic int64_t g_last_intent_ms = 0;
static _Atomic int32_t g_intent_in_flight = 0;
static _Atomic int32_t g_shutting_down = 0;
static bool g_centered_once = false;

static NSString *const kHideMenuBarKey = @"hideMenuBarIcon";
static NSString *const kDidConfigureLoginKey = @"didConfigureLaunchAtLogin";

static dispatch_queue_t get_worker_queue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.illyism.awake.worker", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static int64_t now_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static void post_appkit_wakeup(void) {
    if (atomic_load(&g_shutting_down) != 0) return;
    dispatch_block_t block = ^{
        if (atomic_load(&g_shutting_down) != 0 || NSApp == nil) return;
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:kAwakeWakeEventSubtype
                                            data1:kAwakeWakeEventMagic
                                            data2:0];
        if (ev) {
            [NSApp postEvent:ev atStart:YES];
        }
    };
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

void awake_mac_wake_signal(int32_t wfd) {
    if (wfd >= 0) {
        uint8_t b = 1;
        (void)write(wfd, &b, 1);
    }
    post_appkit_wakeup();
}

static void signal_global_wake(void) {
    int wfd = atomic_load(&g_wake_w);
    awake_mac_wake_signal((int32_t)wfd);
}

void awake_mac_wake_drain(int32_t rfd) {
    if (rfd < 0) return;
    uint8_t buf[64];
    while (read(rfd, buf, sizeof(buf)) > 0) {}
}

int32_t awake_mac_wake_pipe_open(int32_t *out_fds, uint64_t out_cap) {
    if (!out_fds || out_cap < 2) return -1;
    int fds[2];
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(fds[i], F_GETFL, 0);
        if (fl >= 0) fcntl(fds[i], F_SETFL, fl | O_NONBLOCK);
        fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    }
    atomic_store(&g_wake_r, fds[0]);
    atomic_store(&g_wake_w, fds[1]);
    out_fds[0] = (int32_t)fds[0];
    out_fds[1] = (int32_t)fds[1];
    return 0;
}

void awake_mac_wake_pipe_close(int32_t rfd, int32_t wfd) {
    atomic_store(&g_wake_r, -1);
    atomic_store(&g_wake_w, -1);
    if (rfd >= 0) close(rfd);
    if (wfd >= 0) close(wfd);
}

int32_t awake_mac_launch_flags(void) {
    int *argcp = _NSGetArgc();
    char ***argvp = _NSGetArgv();
    if (!argcp || !argvp || !*argvp) return 0;
    int argc = *argcp;
    char **argv = *argvp;
    int32_t flags = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!a) continue;
        if (strcmp(a, "--lock") == 0) flags |= AWAKE_LAUNCH_LOCK;
        else if (strcmp(a, "--reload") == 0) flags |= AWAKE_LAUNCH_RELOAD;
        else if (strcmp(a, "--version") == 0 || strcmp(a, "-v") == 0) flags |= AWAKE_LAUNCH_VERSION;
        else if (strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0) flags |= AWAKE_LAUNCH_HELP;
        else if (strcmp(a, "--welcome") == 0 || strcmp(a, "--show") == 0) flags |= AWAKE_LAUNCH_WELCOME;
    }
    return flags;
}

void awake_mac_write_line(int32_t is_err, const uint8_t *msg_bytes, uint64_t msg_len) {
    int fd = is_err ? STDERR_FILENO : STDOUT_FILENO;
    if (msg_bytes && msg_len > 0) {
        (void)write(fd, msg_bytes, (size_t)msg_len);
    }
    uint8_t nl = '\n';
    (void)write(fd, &nl, 1);
}

static void push_cmd(int32_t cmd) {
    pthread_mutex_lock(&g_cmd_mu);
    int next = (g_cmd_tail + 1) % CMD_Q_CAP;
    if (next != g_cmd_head) {
        g_cmd_q[g_cmd_tail] = cmd;
        g_cmd_tail = next;
    }
    pthread_mutex_unlock(&g_cmd_mu);
    signal_global_wake();
}

int32_t awake_mac_poll_cmd(void) {
    int32_t cmd = AWAKE_CMD_NONE;
    pthread_mutex_lock(&g_cmd_mu);
    if (g_cmd_head != g_cmd_tail) {
        cmd = g_cmd_q[g_cmd_head];
        g_cmd_head = (g_cmd_head + 1) % CMD_Q_CAP;
    }
    pthread_mutex_unlock(&g_cmd_mu);
    return cmd;
}

static void push_snap(const AwakeSnap *snap) {
    if (atomic_load(&g_shutting_down) != 0) return;
    pthread_mutex_lock(&g_snap_mu);
    if (g_snap_head != g_snap_tail && snap->op_done == AWAKE_OP_DONE_NONE) {
        int last = (g_snap_tail + SNAP_Q_CAP - 1) % SNAP_Q_CAP;
        if (g_snap_q[last].op_done == AWAKE_OP_DONE_NONE) {
            g_snap_q[last] = *snap;
            pthread_mutex_unlock(&g_snap_mu);
            signal_global_wake();
            return;
        }
    }
    int next = (g_snap_tail + 1) % SNAP_Q_CAP;
    if (next == g_snap_head) {
        // Drop oldest pure status check if full, keeping op_done intact where possible.
        if (g_snap_q[g_snap_head].op_done == AWAKE_OP_DONE_NONE) {
            g_snap_head = (g_snap_head + 1) % SNAP_Q_CAP;
        }
    }
    next = (g_snap_tail + 1) % SNAP_Q_CAP;
    if (next != g_snap_head) {
        g_snap_q[g_snap_tail] = *snap;
        g_snap_tail = next;
    }
    pthread_mutex_unlock(&g_snap_mu);
    signal_global_wake();
}

// ============================================================================
// Pure Snapshot Reader & Worker Helpers (Runs on Serial GCD Queue or menuWillOpen)
// ============================================================================

int32_t awake_mac_is_launch_at_login(void) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            return [SMAppService mainAppService].status == SMAppServiceStatusEnabled ? 1 : 0;
        }
        return 0;
    }
}

int32_t awake_mac_toggle_launch_at_login(void) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            SMAppService *svc = [SMAppService mainAppService];
            if (svc.status == SMAppServiceStatusEnabled) {
                [svc unregisterAndReturnError:nil];
            } else {
                [svc registerAndReturnError:nil];
            }
            return svc.status == SMAppServiceStatusEnabled ? 1 : 0;
        }
        return 0;
    }
}

int32_t awake_mac_is_sudo_installed(void) {
    return access("/etc/sudoers.d/awake", F_OK) == 0 ? 1 : 0;
}

int32_t awake_mac_is_cli_installed(void) {
    char home[PATH_MAX];
    uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
    home[hlen] = '\0';
    char local_bin[PATH_MAX];
    int n = snprintf(local_bin, sizeof(local_bin), "%s/.local/bin/awake", home);
    const char *cands[3] = {
        (n > 0 && (size_t)n < sizeof(local_bin)) ? local_bin : NULL,
        "/opt/homebrew/bin/awake",
        "/usr/local/bin/awake",
    };
    for (int i = 0; i < 3; i++) {
        if (cands[i] && access(cands[i], X_OK) == 0) return 1;
    }
    return 0;
}

static bool read_trimmed_cstr(const char *path, char *out, size_t out_cap) {
    if (!path || !out || out_cap == 0) return false;
    out[0] = '\0';
    uint8_t buf[512];
    int64_t n = awake_sys_read_file_safe((const uint8_t *)path, (uint64_t)strlen(path), buf, sizeof(buf) - 1);
    if (n <= 0) return false;
    buf[n] = '\0';
    size_t start = 0;
    while (start < (size_t)n && (buf[start] == ' ' || buf[start] == '\t' || buf[start] == '\r' || buf[start] == '\n')) {
        start++;
    }
    size_t end = (size_t)n;
    while (end > start && (buf[end - 1] == ' ' || buf[end - 1] == '\t' || buf[end - 1] == '\r' || buf[end - 1] == '\n')) {
        end--;
    }
    size_t len = end - start;
    if (len >= out_cap) len = out_cap - 1;
    memcpy(out, buf + start, len);
    out[len] = '\0';
    return len > 0;
}

static int64_t read_i64_file(const char *path) {
    char buf[64];
    if (!read_trimmed_cstr(path, buf, sizeof(buf))) return -1;
    char *endp = NULL;
    errno = 0;
    long long v = strtoll(buf, &endp, 10);
    if (errno != 0 || !endp || *endp != '\0') return -1;
    return (int64_t)v;
}

static void format_rem_short(int64_t secs, char *out, size_t out_cap) {
    if (secs >= 3600) {
        int64_t h = secs / 3600;
        int64_t m = ((secs % 3600) + 59) / 60;
        if (m > 0) {
            snprintf(out, out_cap, "%lldh %lldm", (long long)h, (long long)m);
        } else {
            snprintf(out, out_cap, "%lldh", (long long)h);
        }
    } else {
        int64_t clamped = secs < 1 ? 1 : secs;
        snprintf(out, out_cap, "%lldm", (long long)((clamped + 59) / 60));
    }
}

static void read_snapshot_internal(AwakeSnap *out, int32_t op_done) {
    memset(out, 0, sizeof(*out));
    out->batt_pct = -1;
    out->temp_c = -1;
    out->op_done = op_done;
    out->intent_busy = (atomic_load(&g_intent_in_flight) > 0);

    char home[PATH_MAX];
    uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
    home[hlen] = '\0';

    char pid_file[PATH_MAX];
    char watch_file[PATH_MAX];
    char paused_file[PATH_MAX];
    char until_file[PATH_MAX];
    char last_stop_file[PATH_MAX];

    snprintf(pid_file, sizeof(pid_file), "%s/.cache/awake/caffeinate.pid", home);
    snprintf(watch_file, sizeof(watch_file), "%s/.cache/awake/watch.pid", home);
    snprintf(paused_file, sizeof(paused_file), "%s/.cache/awake/paused", home);
    snprintf(until_file, sizeof(until_file), "%s/.cache/awake/until", home);
    snprintf(last_stop_file, sizeof(last_stop_file), "%s/.cache/awake/last_stop", home);

    bool sleep_dis = (awake_sys_sleep_disabled() != 0);
    int64_t pid_v = read_i64_file(pid_file);
    if (pid_v > 1 && pid_v <= INT32_MAX) {
        int32_t pid = (int32_t)pid_v;
        bool caff_ok = (awake_sys_pid_alive(pid) != 0) && (awake_sys_is_caffeinate_pid(pid) != 0);
        out->is_on = caff_ok && sleep_dis;
        out->is_stale = !out->is_on;
        out->paused_orphan = false;
    } else {
        bool paused_exists = (awake_sys_file_exists_regular((const uint8_t *)paused_file, (uint64_t)strlen(paused_file)) != 0);
        int64_t watch_v = read_i64_file(watch_file);
        bool watch_alive = (watch_v > 1 && watch_v <= INT32_MAX && awake_sys_pid_alive((int32_t)watch_v) != 0);
        out->is_on = false;
        out->is_stale = sleep_dis;
        out->paused_orphan = paused_exists && !watch_alive;
    }

    int64_t until_ts = read_i64_file(until_file);
    if (until_ts > 0) {
        int64_t now = awake_sys_epoch_secs();
        if (until_ts > now) {
            format_rem_short(until_ts - now, out->rem, sizeof(out->rem));
        }
    }

    (void)read_trimmed_cstr(paused_file, out->paused, sizeof(out->paused));
    (void)read_trimmed_cstr(last_stop_file, out->last_stop, sizeof(out->last_stop));

    int32_t batt[5] = { -1, 0, 0, -1, 0 };
    (void)awake_sys_battery_telemetry(batt, 5);
    out->batt_pct = batt[0];
    out->on_ac = (batt[1] != 0);
    out->temp_c = batt[3];
    out->has_battery = (batt[4] != 0);
    out->lid_closed = (awake_sys_lid_closed() != 0);
    out->sudo_ready = (awake_mac_is_sudo_installed() != 0);
    out->cli_ready = (awake_mac_is_cli_installed() != 0);
    out->launch_at_login = (awake_mac_is_launch_at_login() != 0);
}

static void export_snap_to_buffers(
    const AwakeSnap *s,
    int32_t *flags_out,
    uint64_t flags_cap,
    uint8_t *rem_out,
    uint64_t rem_cap,
    uint8_t *paused_out,
    uint64_t paused_cap,
    uint8_t *last_out,
    uint64_t last_cap,
    uint64_t *lens_out,
    uint64_t lens_cap
) {
    if (flags_out && flags_cap >= 13) {
        flags_out[0] = s->is_on ? 1 : 0;
        flags_out[1] = s->is_stale ? 1 : 0;
        flags_out[2] = s->paused_orphan ? 1 : 0;
        flags_out[3] = s->lid_closed ? 1 : 0;
        flags_out[4] = s->has_battery ? 1 : 0;
        flags_out[5] = s->on_ac ? 1 : 0;
        flags_out[6] = s->batt_pct;
        flags_out[7] = s->temp_c;
        flags_out[8] = s->sudo_ready ? 1 : 0;
        flags_out[9] = s->cli_ready ? 1 : 0;
        flags_out[10] = s->launch_at_login ? 1 : 0;
        flags_out[11] = s->op_done;
        flags_out[12] = s->intent_busy ? 1 : 0;
    }
    size_t rlen = strlen(s->rem);
    if (rem_out && rem_cap > 0) {
        if (rlen > (size_t)rem_cap) rlen = (size_t)rem_cap;
        memcpy(rem_out, s->rem, rlen);
    } else {
        rlen = 0;
    }
    size_t plen = strlen(s->paused);
    if (paused_out && paused_cap > 0) {
        if (plen > (size_t)paused_cap) plen = (size_t)paused_cap;
        memcpy(paused_out, s->paused, plen);
    } else {
        plen = 0;
    }
    size_t llen = strlen(s->last_stop);
    if (last_out && last_cap > 0) {
        if (llen > (size_t)last_cap) llen = (size_t)last_cap;
        memcpy(last_out, s->last_stop, llen);
    } else {
        llen = 0;
    }
    if (lens_out && lens_cap >= 3) {
        lens_out[0] = (uint64_t)rlen;
        lens_out[1] = (uint64_t)plen;
        lens_out[2] = (uint64_t)llen;
    }
}

void awake_mac_read_snapshot(
    int32_t *flags_out,
    uint64_t flags_cap,
    uint8_t *rem_out,
    uint64_t rem_cap,
    uint8_t *paused_out,
    uint64_t paused_cap,
    uint8_t *last_out,
    uint64_t last_cap,
    uint64_t *lens_out,
    uint64_t lens_cap
) {
    AwakeSnap s;
    read_snapshot_internal(&s, AWAKE_OP_DONE_NONE);
    export_snap_to_buffers(&s, flags_out, flags_cap, rem_out, rem_cap, paused_out, paused_cap, last_out, last_cap, lens_out, lens_cap);
}

int32_t awake_mac_poll_snap(
    int32_t *flags_out,
    uint64_t flags_cap,
    uint8_t *rem_out,
    uint64_t rem_cap,
    uint8_t *paused_out,
    uint64_t paused_cap,
    uint8_t *last_out,
    uint64_t last_cap,
    uint64_t *lens_out,
    uint64_t lens_cap
) {
    AwakeSnap s;
    bool found = false;
    pthread_mutex_lock(&g_snap_mu);
    if (g_snap_head != g_snap_tail) {
        s = g_snap_q[g_snap_head];
        g_snap_head = (g_snap_head + 1) % SNAP_Q_CAP;
        found = true;
    }
    pthread_mutex_unlock(&g_snap_mu);
    if (!found) return 0;
    export_snap_to_buffers(&s, flags_out, flags_cap, rem_out, rem_cap, paused_out, paused_cap, last_out, last_cap, lens_out, lens_cap);
    return 1;
}

static bool resolve_cli_path(char *out_path, size_t out_cap) {
    @autoreleasepool {
        char home[PATH_MAX];
        uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
        home[hlen] = '\0';

        NSString *bundled = [[NSBundle mainBundle] pathForResource:@"awake" ofType:nil];
        char local_bin[PATH_MAX];
        int ln = snprintf(local_bin, sizeof(local_bin), "%s/.local/bin/awake", home);

        const char *cands[4] = {
            bundled ? bundled.UTF8String : NULL,
            (ln > 0 && (size_t)ln < sizeof(local_bin)) ? local_bin : NULL,
            "/opt/homebrew/bin/awake",
            "/usr/local/bin/awake",
        };
        for (int i = 0; i < 4; i++) {
            const char *c = cands[i];
            if (!c || c[0] == '\0') continue;
            if (awake_sys_is_trusted_exec((const uint8_t *)c, (uint64_t)strlen(c), 1)) {
                char resolved[PATH_MAX];
                if (realpath(c, resolved) && strlen(resolved) < out_cap) {
                    strcpy(out_path, resolved);
                    return true;
                }
            }
        }
    }
    return false;
}

static int32_t run_cli_cstr(const char *arg) {
    char cli[PATH_MAX];
    if (!resolve_cli_path(cli, sizeof(cli))) return -1;

    char *argv[3];
    argv[0] = cli;
    if (arg && arg[0] != '\0') {
        argv[1] = (char *)arg;
        argv[2] = NULL;
    } else {
        argv[1] = NULL;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, cli, &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return -1;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
}

static int32_t install_sudo_interactive_sync(void) {
    const char *script =
        "do shell script \""
        "tmp=$(mktemp /tmp/awake-sudoers.XXXXXX) || exit 1\n"
        "printf '%s\\\\n' '# Awake lid-sleep rule (exact commands only)' "
        "'%admin ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1' > \\\"$tmp\\\"\n"
        "/usr/sbin/visudo -cf \\\"$tmp\\\" >/dev/null 2>&1 && "
        "/usr/bin/install -m 0440 -o root -g wheel \\\"$tmp\\\" /etc/sudoers.d/awake\n"
        "rc=$?\n"
        "rm -f \\\"$tmp\\\"\n"
        "exit $rc"
        "\" with administrator privileges";

    char *argv[] = { "/usr/bin/osascript", "-e", (char *)script, NULL };
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, "/usr/bin/osascript", &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return 0;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return 0;
    }
    return (WIFEXITED(status) && WEXITSTATUS(status) == 0 && awake_mac_is_sudo_installed()) ? 1 : 0;
}

static int32_t install_cli_symlinks_sync(void) {
    @autoreleasepool {
        NSString *bundled = [[NSBundle mainBundle] pathForResource:@"awake" ofType:nil];
        if (!bundled) return 0;
        const char *bstr = bundled.UTF8String;
        if (!awake_sys_is_trusted_exec((const uint8_t *)bstr, (uint64_t)strlen(bstr), 1)) return 0;

        char home[PATH_MAX];
        uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
        if (hlen == 0) return 0;
        home[hlen] = '\0';

        NSString *binDir = [NSString stringWithFormat:@"%s/.local/bin", home];
        NSError *err = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:binDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&err];
        if (err) return 0;

        NSString *awakeDest = [binDir stringByAppendingPathComponent:@"awake"];
        NSString *asleepDest = [binDir stringByAppendingPathComponent:@"asleep"];
        [[NSFileManager defaultManager] removeItemAtPath:awakeDest error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:asleepDest error:nil];
        if (![[NSFileManager defaultManager] createSymbolicLinkAtPath:awakeDest withDestinationPath:bundled error:nil]) {
            return 0;
        }
        if (![[NSFileManager defaultManager] createSymbolicLinkAtPath:asleepDest withDestinationPath:@"awake" error:nil]) {
            return 0;
        }
        return 1;
    }
}

static bool perform_set_awake_sync(bool turn_on, const char *duration, AwakeSnap *final_out) {
    (void)awake_sys_set_clamshell_disabled(turn_on ? 1 : 0);
    const char *cli_arg = turn_on ? (duration ? duration : "") : "stop";
    (void)run_cli_cstr(cli_arg);

    AwakeSnap snap1;
    read_snapshot_internal(&snap1, AWAKE_OP_DONE_NONE);
    bool active = snap1.is_on;
    if (turn_on && !active && !snap1.sudo_ready) {
        if (install_sudo_interactive_sync() != 0) {
            (void)run_cli_cstr(cli_arg);
            AwakeSnap snap2;
            read_snapshot_internal(&snap2, AWAKE_OP_DONE_NONE);
            active = snap2.is_on;
        }
    }
    (void)awake_sys_set_clamshell_disabled(active ? 1 : 0);
    awake_sys_reload_controls_inproc();
    if (final_out) {
        read_snapshot_internal(final_out, AWAKE_OP_DONE_SET_AWAKE);
    }
    return active;
}

void awake_mac_dispatch_job(int32_t kind, const uint8_t *arg_bytes, uint64_t arg_len) {
    if (atomic_load(&g_shutting_down) != 0) return;
    NSString *argStr = ((arg_bytes && arg_len > 0)
        ? [[NSString alloc] initWithBytes:arg_bytes length:(NSUInteger)arg_len encoding:NSUTF8StringEncoding]
        : nil) ?: @"";

    dispatch_async(get_worker_queue(), ^{
        if (atomic_load(&g_shutting_down) != 0) return;
        @autoreleasepool {
            switch (kind) {
                case AWAKE_JOB_CHECK: {
                    AwakeSnap snap;
                    read_snapshot_internal(&snap, AWAKE_OP_DONE_NONE);
                    if (snap.is_on) {
                        (void)awake_sys_set_clamshell_disabled(1);
                    }
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_SET_AWAKE_ON: {
                    AwakeSnap snap;
                    (void)perform_set_awake_sync(true, argStr.UTF8String, &snap);
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_SET_AWAKE_OFF: {
                    AwakeSnap snap;
                    (void)perform_set_awake_sync(false, "", &snap);
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_SETUP_SUDO: {
                    (void)install_sudo_interactive_sync();
                    AwakeSnap snap;
                    read_snapshot_internal(&snap, AWAKE_OP_DONE_SUDO);
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_INSTALL_CLI: {
                    (void)install_cli_symlinks_sync();
                    AwakeSnap snap;
                    read_snapshot_internal(&snap, AWAKE_OP_DONE_NONE);
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_TOGGLE_LOGIN: {
                    (void)awake_mac_toggle_launch_at_login();
                    AwakeSnap snap;
                    read_snapshot_internal(&snap, AWAKE_OP_DONE_NONE);
                    push_snap(&snap);
                    break;
                }
                case AWAKE_JOB_RUN_SLEEP_HOOK: {
                    char home[PATH_MAX];
                    uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
                    home[hlen] = '\0';
                    char hook[PATH_MAX];
                    int hn = snprintf(hook, sizeof(hook), "%s/.config/awake/on-sleep", home);
                    if (hn > 0 && (size_t)hn < sizeof(hook)) {
                        if (awake_sys_is_trusted_exec((const uint8_t *)hook, (uint64_t)hn, 0) != 0) {
                            (void)run_cli_cstr("--on-sleep");
                        }
                    }
                    break;
                }
                case AWAKE_JOB_RESUME_WATCHER: {
                    (void)run_cli_cstr("--resume");
                    AwakeSnap snap;
                    read_snapshot_internal(&snap, AWAKE_OP_DONE_NONE);
                    push_snap(&snap);
                    break;
                }
                default:
                    break;
            }
        }
    });
}

// Called from host-app Swift `SetAwakeIntent.perform()` (openAppWhenRun = true).
// Runs serialized on `g_worker_q`, suppresses welcome auto-open, supports full Touch ID flow
// without arbitrary short timeouts, and returns 1 on success or 0 when `on && !active` (needsSudoRule).
int32_t awake_mac_intent_set_awake_sync(int32_t on) {
    atomic_store(&g_last_intent_ms, now_monotonic_ms());
    atomic_fetch_add(&g_intent_in_flight, 1);
    __block int32_t ok = 0;
    dispatch_sync(get_worker_queue(), ^{
        @autoreleasepool {
            bool turn_on = (on != 0);
            AwakeSnap snap;
            bool active = perform_set_awake_sync(turn_on, "", &snap);
            atomic_store(&g_last_intent_ms, now_monotonic_ms());
            atomic_fetch_sub(&g_intent_in_flight, 1);
            snap.op_done = AWAKE_OP_DONE_NONE;
            snap.intent_busy = (atomic_load(&g_intent_in_flight) > 0);
            push_snap(&snap);
            ok = (turn_on && !active) ? 0 : 1;
        }
    });
    return ok;
}

// ============================================================================
// Snapshot & Menu Bar Controller
// ============================================================================

typedef struct {
    bool is_on;
    bool is_paused;
    bool sudo_ready;
    bool cli_ready;
    bool launch_at_login;
    bool lid_closed;
    bool has_battery;
    bool on_ac;
    int32_t batt_pct;
    int32_t temp_c;
} AwakeMenuFlags;

@interface AwakeMacBridge : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, assign) AwakeMenuFlags flags;
@property (nonatomic, copy) NSString *remText;
@property (nonatomic, copy) NSString *pausedReason;
@property (nonatomic, copy) NSString *lastStop;
@property (nonatomic, copy) NSString *cachePath;
@property (nonatomic, assign) BOOL forceWelcome;
@property (nonatomic, assign) BOOL didFinishLaunching;
@property (nonatomic, assign) BOOL launchedAsLoginItem;
@property (nonatomic, strong) dispatch_source_t dirSource;
@property (nonatomic, assign) IONotificationPortRef notifyPort;
@property (nonatomic, assign) io_object_t rootNote;
@property (nonatomic, strong) id<NSObject> willSleepObserver;
@property (nonatomic, strong) id<NSObject> didWakeObserver;
@end

static AwakeMacBridge *g_bridge = nil;

static bool is_launched_as_login_item(void) {
    NSAppleEventDescriptor *ev = [[NSAppleEventManager sharedAppleEventManager] currentAppleEvent];
    if (!ev || ev.eventID != kAEOpenApplication) return false;
    NSAppleEventDescriptor *prop = [ev paramDescriptorForKeyword:keyAEPropData];
    return prop && prop.enumCodeValue == keyAELaunchedAsLogInItem;
}

static void root_domain_callback(void *refcon, io_service_t service, natural_t msg_type, void *msg_arg) {
    (void)refcon;
    (void)service;
    (void)msg_type;
    (void)msg_arg;
    push_cmd(AWAKE_CMD_CHECK);
}

@implementation AwakeMacBridge

- (instancetype)init {
    self = [super init];
    if (self) {
        _remText = @"";
        _pausedReason = @"";
        _lastStop = @"";
        _cachePath = @"";
    }
    return self;
}

- (void)applySnapStruct:(const AwakeSnap *)s {
    AwakeMenuFlags f;
    f.is_on = s->is_on;
    f.is_paused = (s->paused[0] != '\0');
    f.sudo_ready = s->sudo_ready;
    f.cli_ready = s->cli_ready;
    f.launch_at_login = s->launch_at_login;
    f.lid_closed = s->lid_closed;
    f.has_battery = s->has_battery;
    f.on_ac = s->on_ac;
    f.batt_pct = s->batt_pct;
    f.temp_c = s->temp_c;
    self.flags = f;
    self.remText = (s->rem[0] ? [NSString stringWithUTF8String:s->rem] : nil) ?: @"";
    self.pausedReason = (s->paused[0] ? [NSString stringWithUTF8String:s->paused] : nil) ?: @"";
    self.lastStop = (s->last_stop[0] ? [NSString stringWithUTF8String:s->last_stop] : nil) ?: @"";
    [self updateStatusItem];
}

- (void)refreshSnapshotSync {
    AwakeSnap s;
    read_snapshot_internal(&s, AWAKE_OP_DONE_NONE);
    [self applySnapStruct:&s];
}

- (void)scheduleDelayedHiddenRefresh {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1000 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (atomic_load(&g_shutting_down) != 0) return;
        push_cmd(AWAKE_CMD_REFRESH_HIDDEN);
    });
}

- (void)setupStatusItem {
    if (self.statusItem != nil) return;
    NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;
    item.menu = menu;
    self.statusItem = item;
    [self updateStatusItem];
    [self scheduleDelayedHiddenRefresh];
}

- (void)removeStatusItem {
    if (self.statusItem != nil) {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.statusItem];
        self.statusItem = nil;
    }
}

- (void)updateStatusItem {
    NSStatusBarButton *button = self.statusItem.button;
    if (!button) return;
    NSString *sym = self.flags.is_on
        ? @"cup.and.heat.waves.fill"
        : (self.flags.is_paused ? @"pause.circle" : @"cup.and.saucer");
    NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:@"Awake"];
    if (img) {
        img.template = YES;
        button.image = img;
        button.imagePosition = NSImageLeading;
    }
    if (self.flags.is_on && self.remText.length > 0) {
        button.title = [NSString stringWithFormat:@" %@", self.remText];
    } else {
        button.title = @"";
    }
}

- (BOOL)isStatusItemHidden {
    NSWindow *win = self.statusItem.button.window;
    if (!win || !(win.occlusionState & NSWindowOcclusionStateVisible) || !win.screen) {
        return YES;
    }
    NSScreen *screen = win.screen;
    if (@available(macOS 12.0, *)) {
        NSRect left = screen.auxiliaryTopLeftArea;
        NSRect right = screen.auxiliaryTopRightArea;
        if (left.size.width > 0 && right.size.width > 0) {
            CGFloat x = NSMidX(win.frame) - NSMinX(screen.frame);
            if (x > left.size.width && x < screen.frame.size.width - right.size.width) {
                return YES;
            }
        }
    }
    return NO;
}

- (void)bootstrapAfterLaunch:(BOOL)asLoginItem {
    if (self.didFinishLaunching) return;
    self.didFinishLaunching = YES;
    self.launchedAsLoginItem = asLoginItem;

    // Auto-register Launch at Login once when running outside DMG / AppTranslocation.
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath] ?: @"";
    BOOL mounted = [bundlePath hasPrefix:@"/Volumes/"] || [bundlePath containsString:@"/AppTranslocation/"];
    if (!mounted && ![[NSUserDefaults standardUserDefaults] boolForKey:kDidConfigureLoginKey]) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDidConfigureLoginKey];
        if (@available(macOS 13.0, *)) {
            SMAppService *svc = [SMAppService mainAppService];
            if (svc.status != SMAppServiceStatusEnabled) {
                [svc registerAndReturnError:nil];
            }
        }
    }

    if (![[NSUserDefaults standardUserDefaults] boolForKey:kHideMenuBarKey]) {
        [self setupStatusItem];
    }

    if (self.cachePath.length > 0) {
        [self observeCacheDir:self.cachePath];
    }
    [self observeClamshell];
    [self observeWorkspace];

    if (self.forceWelcome) {
        if (self.statusItem == nil) {
            [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
            [self setupStatusItem];
        } else {
            [self scheduleDelayedHiddenRefresh];
        }
        push_cmd(AWAKE_CMD_OPEN_WELCOME);
    } else if (!self.launchedAsLoginItem && [[NSProcessInfo processInfo] systemUptime] > 180.0) {
        [self scheduleMaybeWelcome];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    BOOL asLoginItem = is_launched_as_login_item() ? YES : NO;
    [self bootstrapAfterLaunch:asLoginItem];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    [self scheduleMaybeWelcome];
    return NO;
}

- (void)menuWillOpen:(NSMenu *)menu {
    // Refresh live battery, temperature, remaining time, and sudo/CLI readiness right when opened.
    [self refreshSnapshotSync];

    [menu removeAllItems];
    AwakeMenuFlags f = self.flags;
    BOOL hasRem = (self.remText.length > 0);
    BOOL hasPaused = (self.pausedReason.length > 0);

    NSString *titleText = nil;
    if (f.is_on) {
        titleText = hasRem
            ? [NSString stringWithFormat:@"Awake · %@ remaining", self.remText]
            : @"Awake · Lid Sleep Disabled";
    } else if (hasPaused) {
        titleText = [NSString stringWithFormat:@"Paused · %@", self.pausedReason];
    } else {
        titleText = @"Asleep · Normal Sleep";
    }
    NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:titleText action:nil keyEquivalent:@""];
    header.enabled = NO;
    [menu addItem:header];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (f.has_battery && f.batt_pct >= 0) {
        [parts addObject:[NSString stringWithFormat:@"Battery %d%% (%@)", f.batt_pct, f.on_ac ? @"AC" : @"Battery"]];
    }
    if (f.temp_c >= 0) {
        [parts addObject:[NSString stringWithFormat:@"%d°C", f.temp_c]];
    }
    [parts addObject:(f.lid_closed ? @"Lid Closed" : @"Lid Open")];
    NSMenuItem *sub = [[NSMenuItem alloc] initWithTitle:[parts componentsJoinedByString:@" · "] action:nil keyEquivalent:@""];
    sub.enabled = NO;
    [menu addItem:sub];

    if (self.lastStop.length > 0 && !hasPaused) {
        NSString *stopTitle = [NSString stringWithFormat:@"Last safety pause: %@", self.lastStop];
        NSMenuItem *stopItem = [[NSMenuItem alloc] initWithTitle:stopTitle action:nil keyEquivalent:@""];
        stopItem.enabled = NO;
        [menu addItem:stopItem];
    }

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open Awake..." action:@selector(onOpenWelcome:) keyEquivalent:@""];
    openItem.target = self;
    [menu addItem:openItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *keepOn = [[NSMenuItem alloc] initWithTitle:@"Keep Awake Indefinitely" action:@selector(onKeepIndef:) keyEquivalent:@""];
    keepOn.target = self;
    keepOn.state = (f.is_on && !hasRem) ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:keepOn];

    NSArray<NSArray *> *timers = @[
        @[@"For 30 Minutes", @(AWAKE_CMD_SET_ON_30M)],
        @[@"For 1 Hour", @(AWAKE_CMD_SET_ON_1H)],
        @[@"For 2 Hours", @(AWAKE_CMD_SET_ON_2H)],
        @[@"For 4 Hours", @(AWAKE_CMD_SET_ON_4H)],
    ];
    for (NSArray *pair in timers) {
        NSMenuItem *tItem = [[NSMenuItem alloc] initWithTitle:pair[0] action:@selector(onTimerPick:) keyEquivalent:@""];
        tItem.target = self;
        tItem.tag = [pair[1] integerValue];
        [menu addItem:tItem];
    }

    NSMenuItem *offItem = [[NSMenuItem alloc] initWithTitle:@"Turn Off (Restore Sleep)" action:@selector(onTurnOff:) keyEquivalent:@""];
    offItem.target = self;
    offItem.enabled = (f.is_on || f.is_paused);
    [menu addItem:offItem];

    [menu addItem:[NSMenuItem separatorItem]];

    if (!f.sudo_ready) {
        NSMenuItem *sudoItem = [[NSMenuItem alloc] initWithTitle:@"Enable Lid-Closed Sleep Guard (Touch ID)..." action:@selector(onSetupSudo:) keyEquivalent:@""];
        sudoItem.target = self;
        [menu addItem:sudoItem];
    }
    if (!f.cli_ready) {
        NSMenuItem *cliItem = [[NSMenuItem alloc] initWithTitle:@"Install Command Line Tool (~/.local/bin/awake)" action:@selector(onInstallCli:) keyEquivalent:@""];
        cliItem.target = self;
        [menu addItem:cliItem];
    }
    if (!f.sudo_ready || !f.cli_ready) {
        [menu addItem:[NSMenuItem separatorItem]];
    }

    NSMenuItem *loginItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(onToggleLogin:) keyEquivalent:@""];
    loginItem.target = self;
    loginItem.state = f.launch_at_login ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:loginItem];

    NSMenuItem *hideItem = [[NSMenuItem alloc] initWithTitle:@"Hide Menu Bar Icon (Control Center Only)" action:@selector(onHideMenuBar:) keyEquivalent:@""];
    hideItem.target = self;
    [menu addItem:hideItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit Awake" action:@selector(onQuit:) keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];
}

- (void)onOpenWelcome:(id)sender {
    (void)sender;
    if (self.statusItem == nil) {
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
        [self setupStatusItem];
    } else {
        [self scheduleDelayedHiddenRefresh];
    }
    push_cmd(AWAKE_CMD_OPEN_WELCOME);
}

- (void)onKeepIndef:(id)sender { (void)sender; push_cmd(AWAKE_CMD_SET_ON_INDEF); }
- (void)onTimerPick:(NSMenuItem *)sender { push_cmd((int32_t)sender.tag); }
- (void)onTurnOff:(id)sender { (void)sender; push_cmd(AWAKE_CMD_SET_OFF); }
- (void)onSetupSudo:(id)sender { (void)sender; push_cmd(AWAKE_CMD_SETUP_SUDO); }
- (void)onInstallCli:(id)sender { (void)sender; push_cmd(AWAKE_CMD_INSTALL_CLI); }
- (void)onToggleLogin:(id)sender { (void)sender; push_cmd(AWAKE_CMD_TOGGLE_LOGIN); }

- (void)onHideMenuBar:(id)sender {
    (void)sender;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kHideMenuBarKey];
    [self removeStatusItem];
    push_cmd(AWAKE_CMD_HIDE_MENUBAR);
}

- (void)onQuit:(id)sender { (void)sender; push_cmd(AWAKE_CMD_QUIT); }

- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)event;
    (void)reply;
    [self scheduleMaybeWelcome];
}

- (void)scheduleMaybeWelcome {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (atomic_load(&g_shutting_down) != 0) return;
        if (atomic_load(&g_intent_in_flight) > 0) return;
        int64_t last_ms = atomic_load(&g_last_intent_ms);
        int64_t elapsed = now_monotonic_ms() - last_ms;
        if (last_ms == 0 || elapsed > 5000) {
            if (self.statusItem == nil) {
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
                [self setupStatusItem];
            } else {
                [self scheduleDelayedHiddenRefresh];
            }
            push_cmd(AWAKE_CMD_MAYBE_WELCOME);
        }
    });
}

- (void)observeCacheDir:(NSString *)cachePath {
    [[NSFileManager defaultManager] createDirectoryAtPath:cachePath
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @(0700) }
                                                    error:nil];
    int fd = open(cachePath.UTF8String, O_EVTONLY | O_CLOEXEC);
    if (fd < 0) return;
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME,
        dispatch_get_main_queue()
    );
    if (!src) {
        close(fd);
        return;
    }
    dispatch_source_set_event_handler(src, ^{
        push_cmd(AWAKE_CMD_CHECK);
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);
    self.dirSource = src;
}

- (void)observeClamshell {
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("IOPMrootDomain")
    );
    if (svc == IO_OBJECT_NULL) return;
    IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
    if (!port) {
        IOObjectRelease(svc);
        return;
    }
    self.notifyPort = port;
    CFRunLoopAddSource(
        CFRunLoopGetMain(),
        IONotificationPortGetRunLoopSource(port),
        kCFRunLoopCommonModes
    );
    io_object_t note = IO_OBJECT_NULL;
    IOServiceAddInterestNotification(
        port,
        svc,
        kIOGeneralInterest,
        root_domain_callback,
        (__bridge void *)self,
        &note
    );
    self.rootNote = note;
    IOObjectRelease(svc);
}

- (void)observeWorkspace {
    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    self.willSleepObserver = [nc addObserverForName:NSWorkspaceWillSleepNotification
                                             object:nil
                                              queue:[NSOperationQueue mainQueue]
                                         usingBlock:^(__unused NSNotification *n) {
        awake_sys_lock_screen();
        push_cmd(AWAKE_CMD_WILL_SLEEP);
    }];
    self.didWakeObserver = [nc addObserverForName:NSWorkspaceDidWakeNotification
                                           object:nil
                                            queue:[NSOperationQueue mainQueue]
                                       usingBlock:^(__unused NSNotification *n) {
        push_cmd(AWAKE_CMD_DID_WAKE);
    }];
}

@end

// ============================================================================
// Exported C FFI Entrypoints for Blood `awake_app`
// ============================================================================

void awake_mac_init(const uint8_t *cache_bytes, uint64_t cache_len, int32_t force_welcome) {
    @autoreleasepool {
        atomic_store(&g_shutting_down, 0);
        (void)get_worker_queue();

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        g_bridge = [[AwakeMacBridge alloc] init];
        g_bridge.forceWelcome = (force_welcome != 0) ? YES : NO;
        g_bridge.cachePath = ((cache_bytes && cache_len > 0)
            ? [[NSString alloc] initWithBytes:cache_bytes length:(NSUInteger)cache_len encoding:NSUTF8StringEncoding]
            : nil) ?: @"";

        // Install NSApp.delegate and Apple Event handler BEFORE finishLaunching
        // so cold-launch kAEOpenApplication (login-item check) and kAEReopenApplication are never missed.
        NSApp.delegate = g_bridge;
        NSAppleEventManager *aem = [NSAppleEventManager sharedAppleEventManager];
        [aem setEventHandler:g_bridge
                 andSelector:@selector(handleReopenEvent:withReplyEvent:)
               forEventClass:kCoreEventClass
                  andEventID:kAEReopenApplication];

        [NSApp finishLaunching];

        // Safety fallback if applicationDidFinishLaunching: was not invoked synchronously.
        if (!g_bridge.didFinishLaunching) {
            [g_bridge bootstrapAfterLaunch:NO];
        }
    }
}

void awake_mac_wait_events(int32_t timeout_ms) {
    @autoreleasepool {
        if (!NSApp) {
            if (timeout_ms > 0) usleep((useconds_t)timeout_ms * 1000U);
            return;
        }
        double secs = timeout_ms > 0 ? ((double)timeout_ms / 1000.0) : 0.0;
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:secs];
        for (int i = 0; i < 64; i++) {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:(i == 0 ? until : [NSDate distantPast])
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
            if (!e) break;
            if (e.type == NSEventTypeApplicationDefined &&
                e.subtype == kAwakeWakeEventSubtype &&
                e.data1 == kAwakeWakeEventMagic) {
                // Woken by push_cmd or background worker self-pipe signal.
                break;
            }
            [NSApp sendEvent:e];
        }
        [NSApp updateWindows];
    }
}

void awake_mac_shutdown(void) {
    @autoreleasepool {
        atomic_store(&g_shutting_down, 1);
        if (!g_bridge) return;

        NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
        if (g_bridge.willSleepObserver) {
            [nc removeObserver:g_bridge.willSleepObserver];
            g_bridge.willSleepObserver = nil;
        }
        if (g_bridge.didWakeObserver) {
            [nc removeObserver:g_bridge.didWakeObserver];
            g_bridge.didWakeObserver = nil;
        }

        NSAppleEventManager *aem = [NSAppleEventManager sharedAppleEventManager];
        [aem removeEventHandlerForEventClass:kCoreEventClass andEventID:kAEReopenApplication];

        if (NSApp && NSApp.delegate == g_bridge) {
            NSApp.delegate = nil;
        }
        if (g_bridge.dirSource) {
            dispatch_source_cancel(g_bridge.dirSource);
            g_bridge.dirSource = nil;
        }
        if (g_bridge.rootNote != IO_OBJECT_NULL) {
            IOObjectRelease(g_bridge.rootNote);
            g_bridge.rootNote = IO_OBJECT_NULL;
        }
        if (g_bridge.notifyPort != NULL) {
            IONotificationPortDestroy(g_bridge.notifyPort);
            g_bridge.notifyPort = NULL;
        }
        [g_bridge removeStatusItem];
        g_bridge = nil;
    }
}

void awake_mac_sync_ui(
    const int32_t *flags_arr,
    uint64_t flags_len,
    const uint8_t *rem_bytes,
    uint64_t rem_len,
    const uint8_t *paused_bytes,
    uint64_t paused_len,
    const uint8_t *last_bytes,
    uint64_t last_len
) {
    if (!g_bridge || !flags_arr || flags_len < 10) return;
    @autoreleasepool {
        AwakeMenuFlags f;
        f.is_on = flags_arr[0] != 0;
        f.is_paused = flags_arr[1] != 0;
        f.sudo_ready = flags_arr[2] != 0;
        f.cli_ready = flags_arr[3] != 0;
        f.launch_at_login = flags_arr[4] != 0;
        f.lid_closed = flags_arr[5] != 0;
        f.has_battery = flags_arr[6] != 0;
        f.on_ac = flags_arr[7] != 0;
        f.batt_pct = flags_arr[8];
        f.temp_c = flags_arr[9];

        g_bridge.flags = f;
        g_bridge.remText = ((rem_bytes && rem_len > 0)
            ? [[NSString alloc] initWithBytes:rem_bytes length:(NSUInteger)rem_len encoding:NSUTF8StringEncoding]
            : nil) ?: @"";
        g_bridge.pausedReason = ((paused_bytes && paused_len > 0)
            ? [[NSString alloc] initWithBytes:paused_bytes length:(NSUInteger)paused_len encoding:NSUTF8StringEncoding]
            : nil) ?: @"";
        g_bridge.lastStop = ((last_bytes && last_len > 0)
            ? [[NSString alloc] initWithBytes:last_bytes length:(NSUInteger)last_len encoding:NSUTF8StringEncoding]
            : nil) ?: @"";
        [g_bridge updateStatusItem];
    }
}

// mode: 0 = accessory + reset center flag + restore delegate, 1 = accessory + bring Awake window front, 2 = accessory only
void awake_mac_enforce_accessory_and_front(int32_t mode) {
    @autoreleasepool {
        if (!NSApp) return;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        if (mode == 0) {
            g_centered_once = false;
            if (g_bridge) {
                NSApp.delegate = g_bridge;
            }
            return;
        }
        if (mode != 1) {
            return;
        }
        if (@available(macOS 14.0, *)) {
            [NSApp activate];
        } else {
            [NSApp activateIgnoringOtherApps:YES];
        }
        NSWindow *statusWin = g_bridge ? g_bridge.statusItem.button.window : nil;
        for (NSWindow *win in [NSApp windows]) {
            if (win == statusWin) continue;
            if (![win.title isEqualToString:@"Awake"]) continue;
            if (!g_centered_once) {
                [win center];
                g_centered_once = true;
            }
            [win makeKeyAndOrderFront:nil];
            [win orderFrontRegardless];
        }
    }
}

int32_t awake_mac_is_status_item_hidden(void) {
    @autoreleasepool {
        if (!g_bridge) return 1;
        return [g_bridge isStatusItemHidden] ? 1 : 0;
    }
}

void awake_mac_restore_status_item(void) {
    @autoreleasepool {
        if (!g_bridge) return;
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
        if (g_bridge.statusItem == nil) {
            [g_bridge setupStatusItem];
        } else {
            [g_bridge scheduleDelayedHiddenRefresh];
        }
    }
}

void awake_mac_reload_controls(int32_t pump_ms) {
    @autoreleasepool {
        awake_sys_reload_controls_inproc();
        if (pump_ms > 0 && [NSThread isMainThread]) {
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)pump_ms / 1000.0];
            [[NSRunLoop mainRunLoop] runUntilDate:until];
        }
    }
}
