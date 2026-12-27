// Native macOS IOKit, Darwin, Login.framework, and POSIX layer for Awake.
// Shared between the Blood `awake` CLI/watcher binary and `Awake.app`.

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

#include <crt_externs.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/proc.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <objc/message.h>
#include <objc/runtime.h>

extern char **environ;

static volatile sig_atomic_t g_term_requested = 0;
static volatile pid_t g_fg_child_pid = 0;

static void awake_handle_term(int sig) {
    (void)sig;
    g_term_requested = 1;
    pid_t child = g_fg_child_pid;
    if (child > 1) {
        (void)kill(child, sig);
    }
}

void awake_sys_install_term_handler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = awake_handle_term;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
}

void awake_sys_reset_term_handler(void) {
    g_term_requested = 0;
    g_fg_child_pid = 0;
    signal(SIGTERM, SIG_DFL);
    signal(SIGINT, SIG_DFL);
}

int32_t awake_sys_term_requested(void) {
    return g_term_requested ? 1 : 0;
}

static bool copy_to_cstr(const uint8_t *bytes, uint64_t len, char *buf, size_t cap) {
    if (!bytes || len == 0 || len >= cap) return false;
    memcpy(buf, bytes, (size_t)len);
    buf[len] = '\0';
    return true;
}

static uint64_t copy_cstr_out(const char *s, uint8_t *out_buf, uint64_t out_cap) {
    if (!s || !out_buf || out_cap == 0) return 0;
    size_t n = strlen(s);
    if (n > (size_t)out_cap) n = (size_t)out_cap;
    memcpy(out_buf, s, n);
    return (uint64_t)n;
}

uint64_t awake_sys_argv0_basename(uint8_t *out_buf, uint64_t out_cap) {
    char ***argvp = _NSGetArgv();
    if (!argvp || !*argvp || !(*argvp)[0]) return 0;
    const char *raw = (*argvp)[0];
    const char *slash = strrchr(raw, '/');
    const char *base = slash ? (slash + 1) : raw;
    return copy_cstr_out(base, out_buf, out_cap);
}

uint64_t awake_sys_home_dir(uint8_t *out_buf, uint64_t out_cap) {
    const char *env_home = getenv("HOME");
    if (env_home && env_home[0] == '/') {
        return copy_cstr_out(env_home, out_buf, out_cap);
    }
    struct passwd *pw = getpwuid(getuid());
    if (pw && pw->pw_dir && pw->pw_dir[0] == '/') {
        return copy_cstr_out(pw->pw_dir, out_buf, out_cap);
    }
    return 0;
}

int32_t awake_sys_ensure_cache_dir(const uint8_t *path_bytes, uint64_t path_len) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return -1;

    struct stat st;
    if (lstat(path, &st) == 0) {
        if (S_ISLNK(st.st_mode)) return -2;
        if (!S_ISDIR(st.st_mode)) return -1;
        if (st.st_uid != getuid()) return -3;
        (void)chmod(path, 0700);
        return 0;
    }

    // Create parent components if needed.
    char tmp[PATH_MAX];
    int tn = snprintf(tmp, sizeof(tmp), "%s", path);
    if (tn <= 0 || (size_t)tn >= sizeof(tmp)) return -1;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
                return -1;
            }
            *p = '/';
        }
    }
    if (mkdir(path, 0700) != 0 && errno != EEXIST) {
        return -1;
    }
    if (lstat(path, &st) != 0) return -1;
    if (S_ISLNK(st.st_mode)) return -2;
    if (!S_ISDIR(st.st_mode)) return -1;
    if (st.st_uid != getuid()) return -3;
    (void)chmod(path, 0700);
    return 0;
}

int32_t awake_sys_write_atomic(
    const uint8_t *path_bytes,
    uint64_t path_len,
    const uint8_t *data_bytes,
    uint64_t data_len
) {
    char dest[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, dest, sizeof(dest))) return -1;

    struct stat st;
    if (lstat(dest, &st) == 0 && S_ISLNK(st.st_mode)) {
        return -1;
    }

    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.%d", dest, (int)getpid());
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return -1;

    if (lstat(tmp, &st) == 0) {
        if (S_ISLNK(st.st_mode)) return -1;
        (void)unlink(tmp);
    }

    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;

    uint64_t written = 0;
    while (written < data_len) {
        ssize_t w = write(fd, data_bytes + written, (size_t)(data_len - written));
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            (void)unlink(tmp);
            return -1;
        }
        written += (uint64_t)w;
    }
    if (close(fd) != 0) {
        (void)unlink(tmp);
        return -1;
    }
    if (rename(tmp, dest) != 0) {
        (void)unlink(tmp);
        return -1;
    }
    return 0;
}

int64_t awake_sys_read_file_safe(
    const uint8_t *path_bytes,
    uint64_t path_len,
    uint8_t *out_buf,
    uint64_t out_cap
) {
    char path[PATH_MAX];
    if (!out_buf || out_cap == 0 || !copy_to_cstr(path_bytes, path_len, path, sizeof(path))) {
        return -1;
    }
    struct stat st;
    if (lstat(path, &st) != 0 || S_ISLNK(st.st_mode) || !S_ISREG(st.st_mode)) {
        return -1;
    }
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return -1;
    uint64_t total = 0;
    while (total < out_cap) {
        ssize_t r = read(fd, out_buf + total, (size_t)(out_cap - total));
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (r == 0) break;
        total += (uint64_t)r;
    }
    close(fd);
    return (int64_t)total;
}

int32_t awake_sys_unlink(const uint8_t *path_bytes, uint64_t path_len) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return -1;
    return unlink(path) == 0 ? 0 : -1;
}

int32_t awake_sys_file_exists_regular(const uint8_t *path_bytes, uint64_t path_len) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return 0;
    struct stat st;
    if (lstat(path, &st) != 0) return 0;
    return (S_ISREG(st.st_mode) && !S_ISLNK(st.st_mode)) ? 1 : 0;
}

int32_t awake_sys_path_exists(const uint8_t *path_bytes, uint64_t path_len) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return 0;
    return access(path, F_OK) == 0 ? 1 : 0;
}

int32_t awake_sys_is_trusted_exec(
    const uint8_t *path_bytes,
    uint64_t path_len,
    int32_t allow_symlink
) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return 0;

    uid_t uid = getuid();
    if (!allow_symlink) {
        // Verify parent directory (e.g. ~/.config/awake) is a real dir owned by user and not group/world-writable.
        char dir_buf[PATH_MAX];
        size_t plen = strlen(path);
        if (plen >= sizeof(dir_buf)) return 0;
        memcpy(dir_buf, path, plen + 1);
        char *slash = strrchr(dir_buf, '/');
        if (!slash || slash == dir_buf) return 0;
        *slash = '\0';
        struct stat dst;
        if (lstat(dir_buf, &dst) != 0) return 0;
        if (S_ISLNK(dst.st_mode) || !S_ISDIR(dst.st_mode)) return 0;
        if (dst.st_uid != uid) return 0;
        if ((dst.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;

        struct stat st;
        if (lstat(path, &st) != 0) return 0;
        if (S_ISLNK(st.st_mode) || !S_ISREG(st.st_mode)) return 0;
        if (st.st_uid != uid) return 0;
        if ((st.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;
        return access(path, X_OK) == 0 ? 1 : 0;
    }

    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return 0;
    struct stat st;
    if (stat(resolved, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;
    if (st.st_uid != uid && st.st_uid != 0) return 0;
    if ((st.st_mode & (S_IWGRP | S_IWOTH)) != 0) return 0;
    return access(resolved, X_OK) == 0 ? 1 : 0;
}

// ============================================================================
// Direct IOKit / Darwin / Login.framework Queries
// ============================================================================

static int32_t root_domain_bool(CFStringRef key) {
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("IOPMrootDomain")
    );
    if (svc == IO_OBJECT_NULL) return 0;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    IOObjectRelease(svc);
    if (!prop) return 0;
    int32_t res = 0;
    if (CFGetTypeID(prop) == CFBooleanGetTypeID()) {
        res = CFBooleanGetValue((CFBooleanRef)prop) ? 1 : 0;
    }
    CFRelease(prop);
    return res;
}

int32_t awake_sys_lid_closed(void) {
    return root_domain_bool(CFSTR("AppleClamshellState"));
}

int32_t awake_sys_sleep_disabled(void) {
    return root_domain_bool(CFSTR("SleepDisabled"));
}

int32_t awake_sys_set_clamshell_disabled(int32_t disabled) {
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("IOPMrootDomain")
    );
    if (svc == IO_OBJECT_NULL) return 0;
    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS || conn == IO_OBJECT_NULL) return 0;
    uint64_t input = disabled ? 1ULL : 0ULL;
    uint32_t out_count = 0;
    kr = IOConnectCallScalarMethod(conn, 12, &input, 1, NULL, &out_count);
    IOServiceClose(conn);
    return kr == kIOReturnSuccess ? 1 : 0;
}

int32_t awake_sys_console_locked(void) {
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (root == IO_OBJECT_NULL) return 0;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(root, CFSTR("IOConsoleLocked"), kCFAllocatorDefault, 0);
    IOObjectRelease(root);
    if (!prop) return 0;
    int32_t res = 0;
    if (CFGetTypeID(prop) == CFBooleanGetTypeID()) {
        res = CFBooleanGetValue((CFBooleanRef)prop) ? 1 : 0;
    }
    CFRelease(prop);
    return res;
}

typedef void (*SacLockFn)(void);
static SacLockFn g_sac_lock_fn = NULL;

void awake_sys_lock_screen(void) {
    if (awake_sys_console_locked()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY);
        if (handle) {
            g_sac_lock_fn = (SacLockFn)dlsym(handle, "SACLockScreenImmediate");
        }
    });
    if (g_sac_lock_fn) {
        g_sac_lock_fn();
    }
}

int64_t awake_sys_hid_idle_secs(void) {
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault,
        IOServiceMatching("IOHIDSystem")
    );
    if (svc == IO_OBJECT_NULL) return -1;
    CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("HIDIdleTime"), kCFAllocatorDefault, 0);
    IOObjectRelease(svc);
    if (!prop) return -1;
    int64_t ns = -1;
    if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
        int64_t v = 0;
        if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type, &v)) {
            ns = v;
        }
    } else if (CFGetTypeID(prop) == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)prop);
        if (len >= (CFIndex)sizeof(int64_t)) {
            int64_t v = 0;
            CFDataGetBytes((CFDataRef)prop, CFRangeMake(0, sizeof(int64_t)), (UInt8 *)&v);
            ns = v;
        }
    }
    CFRelease(prop);
    if (ns < 0) return -1;
    return ns / 1000000000LL;
}

static int extract_battery_temp_c(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return -1;
    NSNumber *temp = dict[@"Temperature"];
    if (![temp isKindOfClass:[NSNumber class]] || [temp intValue] <= 0) {
        NSDictionary *bd = dict[@"BatteryData"];
        if ([bd isKindOfClass:[NSDictionary class]]) {
            temp = bd[@"Temperature"];
            if (![temp isKindOfClass:[NSNumber class]] || [temp intValue] <= 0) {
                temp = bd[@"VirtualTemperature"];
            }
        }
    }
    if (![temp isKindOfClass:[NSNumber class]]) return -1;
    int raw_temp = [temp intValue];
    if (raw_temp <= 0) return -1;
    int tc = (raw_temp > 10000) ? ((raw_temp - 27315) / 100) : (raw_temp / 100);
    return (tc >= 0 && tc < 150) ? tc : -1;
}

// out_vals[0] = percent (-1 if absent)
// out_vals[1] = on_ac (0/1)
// out_vals[2] = is_charging (0/1)
// out_vals[3] = temp_c (-1 if absent)
// out_vals[4] = has_battery (0/1)
int32_t awake_sys_battery_telemetry(int32_t *out_vals, uint64_t out_cap) {
    if (!out_vals || out_cap < 5) return -1;
    out_vals[0] = -1;
    out_vals[1] = 0;
    out_vals[2] = 0;
    out_vals[3] = -1;
    out_vals[4] = 0;

    @autoreleasepool {
        io_service_t svc = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        );
        if (svc == IO_OBJECT_NULL) return 0;
        CFMutableDictionaryRef cf_props = NULL;
        kern_return_t kr = IORegistryEntryCreateCFProperties(svc, &cf_props, kCFAllocatorDefault, 0);
        IOObjectRelease(svc);
        if (kr != KERN_SUCCESS || !cf_props) return 0;

        NSDictionary *dict = (__bridge_transfer NSDictionary *)cf_props;
        out_vals[4] = 1;

        NSNumber *ext = dict[@"ExternalConnected"];
        if ([ext isKindOfClass:[NSNumber class]] && [ext boolValue]) {
            out_vals[1] = 1;
        }
        NSNumber *chg = dict[@"IsCharging"];
        if ([chg isKindOfClass:[NSNumber class]] && [chg boolValue]) {
            out_vals[2] = 1;
        }

        NSNumber *cur = dict[@"CurrentCapacity"];
        NSNumber *max = dict[@"MaxCapacity"];
        if ([cur isKindOfClass:[NSNumber class]]) {
            int cur_v = [cur intValue];
            int pct = cur_v;
            if ([max isKindOfClass:[NSNumber class]]) {
                int max_v = [max intValue];
                if (max_v > 0 && max_v != 100) {
                    pct = (int)((double)cur_v * 100.0 / (double)max_v + 0.5);
                }
            }
            if (pct > 100) pct = 100;
            if (pct < 0) pct = 0;
            out_vals[0] = pct;
        }

        int tc = extract_battery_temp_c(dict);
        if (tc < 0) {
            io_service_t pack = IOServiceGetMatchingService(
                kIOMainPortDefault,
                IOServiceMatching("AppleSmartBatteryPack")
            );
            if (pack != IO_OBJECT_NULL) {
                CFMutableDictionaryRef pack_props = NULL;
                kern_return_t pkr = IORegistryEntryCreateCFProperties(pack, &pack_props, kCFAllocatorDefault, 0);
                IOObjectRelease(pack);
                if (pkr == KERN_SUCCESS && pack_props) {
                    NSDictionary *pack_dict = (__bridge_transfer NSDictionary *)pack_props;
                    tc = extract_battery_temp_c(pack_dict);
                }
            }
        }
        if (tc >= 0) {
            out_vals[3] = tc;
        }
    }
    return 0;
}

int32_t awake_sys_thermal_pressure(void) {
    int token = 0;
    uint64_t state = 0;
    if (notify_register_check("com.apple.system.thermalpressurelevel", &token) == NOTIFY_STATUS_OK) {
        uint32_t st = notify_get_state(token, &state);
        notify_cancel(token);
        if (st == NOTIFY_STATUS_OK) {
            return (int32_t)state;
        }
    }
    @autoreleasepool {
        NSProcessInfoThermalState ts = [[NSProcessInfo processInfo] thermalState];
        switch (ts) {
            case NSProcessInfoThermalStateNominal: return 0;
            case NSProcessInfoThermalStateFair: return 1;
            case NSProcessInfoThermalStateSerious: return 2;
            case NSProcessInfoThermalStateCritical: return 3;
            default: return 0;
        }
    }
}

int32_t awake_sys_other_display_assertion(int32_t own_pid) {
    @autoreleasepool {
        CFDictionaryRef cf_dict = NULL;
        if (IOPMCopyAssertionsByProcess(&cf_dict) != kIOReturnSuccess || !cf_dict) {
            return 0;
        }
        NSDictionary *by_proc = (__bridge_transfer NSDictionary *)cf_dict;
        for (id key in by_proc) {
            int32_t pid = [key isKindOfClass:[NSNumber class]] ? [key intValue] : -1;
            if (pid == own_pid) continue;
            NSArray *arr = by_proc[key];
            if (![arr isKindOfClass:[NSArray class]]) continue;
            for (id item in arr) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *atype = ((NSDictionary *)item)[@"AssertType"];
                if (![atype isKindOfClass:[NSString class]]) continue;
                if ([atype isEqualToString:@"PreventUserIdleDisplaySleep"] ||
                    [atype isEqualToString:@"NoDisplaySleepAssertion"]) {
                    return 1;
                }
            }
        }
    }
    return 0;
}

// ============================================================================
// Process, Signals, kqueue, pmset, caffeinate, sudoers, Control Center reload
// ============================================================================

int32_t awake_sys_getpid(void) {
    return (int32_t)getpid();
}

int64_t awake_sys_epoch_secs(void) {
    return (int64_t)time(NULL);
}

int64_t awake_sys_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

void awake_sys_reap_children(void) {
    while (waitpid(-1, NULL, WNOHANG) > 0) {}
}

uint64_t awake_sys_format_stamp_now(uint8_t *out_buf, uint64_t out_cap) {
    if (!out_buf || out_cap == 0) return 0;
    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char buf[64];
    size_t n = strftime(buf, sizeof(buf), "%a %H:%M", &tm_now);
    if (n == 0) return 0;
    if (n > (size_t)out_cap) n = (size_t)out_cap;
    memcpy(out_buf, buf, n);
    return (uint64_t)n;
}

int32_t awake_sys_pid_alive(int32_t pid) {
    if (pid <= 1) return 0;
    if (kill((pid_t)pid, 0) != 0 && errno != EPERM) return 0;
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    if (sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size > 0) {
        if (info.kp_proc.p_stat == SZOMB) return 0;
    }
    return 1;
}

int32_t awake_sys_is_caffeinate_pid(int32_t pid) {
    if (pid <= 1) return 0;
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0 || size == 0) {
        return 0;
    }
    if (info.kp_proc.p_stat == SZOMB) {
        return 0;
    }
    return strcmp(info.kp_proc.p_comm, "caffeinate") == 0 ? 1 : 0;
}

int32_t awake_sys_kill_pid(int32_t pid, int32_t wait_exit) {
    if (pid <= 1) return -1;
    if (kill((pid_t)pid, SIGTERM) != 0 && errno != ESRCH) {
        return -1;
    }
    if (!wait_exit) return 0;
    for (int i = 0; i < 200; i++) {
        int status = 0;
        pid_t w = waitpid((pid_t)pid, &status, WNOHANG);
        if (w == (pid_t)pid) return 0;
        if (kill((pid_t)pid, 0) != 0 && errno == ESRCH) return 0;
        usleep(10000);
    }
    return 0;
}

static int run_spawn_wait(char *const argv[], bool silent, bool capture_stdout, uint8_t *out_buf, uint64_t out_cap, uint64_t *out_len) {
    int pipefd[2] = { -1, -1 };
    if (capture_stdout) {
        if (pipe(pipefd) != 0) return -1;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (silent) {
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        if (!capture_stdout) {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        }
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    }
    if (capture_stdout) {
        posix_spawn_file_actions_addclose(&actions, pipefd[0]);
        posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
        posix_spawn_file_actions_addclose(&actions, pipefd[1]);
    }

    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);

    if (capture_stdout) close(pipefd[1]);
    if (rc != 0) {
        if (capture_stdout) close(pipefd[0]);
        return -1;
    }

    if (capture_stdout) {
        uint64_t total = 0;
        if (out_buf && out_cap > 0) {
            while (total < out_cap) {
                ssize_t r = read(pipefd[0], out_buf + total, (size_t)(out_cap - total));
                if (r < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (r == 0) break;
                total += (uint64_t)r;
            }
        }
        close(pipefd[0]);
        if (out_len) *out_len = total;
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}

int32_t awake_sys_pmset_disablesleep(int32_t val, int32_t allow_interactive) {
    char *vstr = val ? "1" : "0";
    char *argv_ni[] = { "/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "disablesleep", vstr, NULL };
    int rc = run_spawn_wait(argv_ni, true, false, NULL, 0, NULL);
    if (rc == 0) return 0;
    if (!allow_interactive) return rc != 0 ? rc : 1;
    char *argv_i[] = { "/usr/bin/sudo", "/usr/bin/pmset", "-a", "disablesleep", vstr, NULL };
    return run_spawn_wait(argv_i, false, false, NULL, 0, NULL);
}

uint64_t awake_sys_pmset_batt_text(uint8_t *out_buf, uint64_t out_cap) {
    if (!out_buf || out_cap == 0) return 0;
    char *argv[] = { "/usr/bin/pmset", "-g", "batt", NULL };
    uint64_t out_len = 0;
    (void)run_spawn_wait(argv, true, true, out_buf, out_cap, &out_len);
    return out_len;
}

int32_t awake_sys_spawn_caffeinate(int64_t secs, int32_t watch_pid) {
    char secs_buf[32];
    char watch_buf[32];
    char *argv[8];
    int argc = 0;
    argv[argc++] = "/usr/bin/caffeinate";
    argv[argc++] = "-dims";
    if (secs > 0) {
        snprintf(secs_buf, sizeof(secs_buf), "%lld", (long long)secs);
        argv[argc++] = "-t";
        argv[argc++] = secs_buf;
    }
    if (watch_pid > 0) {
        snprintf(watch_buf, sizeof(watch_buf), "%d", (int)watch_pid);
        argv[argc++] = "-w";
        argv[argc++] = watch_buf;
    }
    argv[argc] = NULL;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, "/usr/bin/caffeinate", &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return -1;
    return (int32_t)pid;
}

void awake_sys_spawn_caffeinate_pulse(void) {
    char *argv[] = { "/usr/bin/caffeinate", "-u", "-t", "2", NULL };
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    (void)posix_spawn(&pid, "/usr/bin/caffeinate", &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
}

int32_t awake_sys_spawn_watcher(int32_t caff_pid, int32_t can_resume, int64_t end_ts) {
    char exe_buf[PATH_MAX];
    uint32_t exe_sz = (uint32_t)sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_sz) != 0) {
        return -1;
    }
    char resolved[PATH_MAX];
    const char *exec_path = realpath(exe_buf, resolved) ? resolved : exe_buf;

    char pid_buf[32];
    char res_buf[8];
    char end_buf[32];
    snprintf(pid_buf, sizeof(pid_buf), "%d", (int)caff_pid);
    snprintf(res_buf, sizeof(res_buf), "%d", can_resume ? 1 : 0);
    snprintf(end_buf, sizeof(end_buf), "%lld", (long long)end_ts);

    char *argv[] = { (char *)exec_path, "--_watch", pid_buf, res_buf, end_buf, NULL };

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, exec_path, &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return -1;
    return (int32_t)pid;
}

int32_t awake_sys_kqueue_open(void) {
    int kq = kqueue();
    if (kq >= 0) {
        fcntl(kq, F_SETFD, FD_CLOEXEC);
    }
    return (int32_t)kq;
}

int32_t awake_sys_open_evtonly(const uint8_t *path_bytes, uint64_t path_len) {
    char path[PATH_MAX];
    if (!copy_to_cstr(path_bytes, path_len, path, sizeof(path))) return -1;
    int fd = open(path, O_EVTONLY | O_CLOEXEC);
    return (int32_t)fd;
}

void awake_sys_close_fd(int32_t fd) {
    if (fd >= 0) close(fd);
}

void awake_sys_kqueue_delete_proc(int32_t kq, int32_t pid) {
    if (kq < 0 || pid <= 1) return;
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)pid, EVFILT_PROC, EV_DELETE, 0, 0, NULL);
    (void)kevent(kq, &ev, 1, NULL, 0, NULL);
}

void awake_sys_kqueue_delete_vnode(int32_t kq, int32_t dir_fd) {
    if (kq < 0 || dir_fd < 0) return;
    struct kevent ev;
    EV_SET(&ev, (uintptr_t)dir_fd, EVFILT_VNODE, EV_DELETE, 0, 0, NULL);
    (void)kevent(kq, &ev, 1, NULL, 0, NULL);
}

// Returns bitmask: 1 = watch_pid exited, 2 = vnode changed, 4 = signal/EINTR, 0 = timeout
int32_t awake_sys_kqueue_wait(int32_t kq, int32_t watch_pid, int32_t dir_fd, int32_t timeout_ms) {
    if (kq < 0) {
        if (timeout_ms > 0) usleep((useconds_t)timeout_ms * 1000U);
        return g_term_requested ? 4 : 0;
    }

    struct kevent changes[2];
    int nchanges = 0;
    if (watch_pid > 1) {
        EV_SET(&changes[nchanges++], (uintptr_t)watch_pid, EVFILT_PROC, EV_ADD | EV_ENABLE | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    }
    if (dir_fd >= 0) {
        EV_SET(&changes[nchanges++], (uintptr_t)dir_fd, EVFILT_VNODE, EV_ADD | EV_ENABLE | EV_CLEAR, NOTE_WRITE | NOTE_DELETE | NOTE_RENAME, 0, NULL);
    }

    struct kevent events[4];
    struct timespec ts;
    ts.tv_sec = timeout_ms / 1000;
    ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;

    int n = kevent(kq, changes, nchanges, events, 4, timeout_ms >= 0 ? &ts : NULL);
    if (n < 0) {
        if (errno == EINTR) return 4;
        // If watch_pid already exited before EV_ADD, ESRCH is returned in kevent error or return.
        if (watch_pid > 1 && !awake_sys_pid_alive(watch_pid)) return 1;
        return 0;
    }

    int32_t mask = 0;
    for (int i = 0; i < n; i++) {
        if (events[i].flags & EV_ERROR) {
            if (events[i].filter == EVFILT_PROC && events[i].data == ESRCH) {
                mask |= 1;
            }
            continue;
        }
        if (events[i].filter == EVFILT_PROC) mask |= 1;
        if (events[i].filter == EVFILT_VNODE) mask |= 2;
    }
    if (g_term_requested) mask |= 4;
    return mask;
}

int32_t awake_sys_run_hook(
    const uint8_t *hook_bytes,
    uint64_t hook_len,
    const uint8_t *mode_bytes,
    uint64_t mode_len
) {
    if (!awake_sys_is_trusted_exec(hook_bytes, hook_len, 0)) return 0;
    char hook[PATH_MAX];
    char mode[64];
    if (!copy_to_cstr(hook_bytes, hook_len, hook, sizeof(hook))) return 0;
    if (!copy_to_cstr(mode_bytes, mode_len, mode, sizeof(mode))) return 0;
    char *argv[] = { hook, mode, NULL };
    return run_spawn_wait(argv, false, false, NULL, 0, NULL);
}

void awake_sys_notify(const uint8_t *msg_bytes, uint64_t msg_len) {
    char msg[512];
    if (!copy_to_cstr(msg_bytes, msg_len, msg, sizeof(msg))) return;
    char *argv[] = {
        "/usr/bin/osascript",
        "-e",
        "on run argv\ndisplay notification (item 1 of argv) with title \"awake\"\nend run",
        "--",
        msg,
        NULL
    };
    (void)run_spawn_wait(argv, true, false, NULL, 0, NULL);
}

void awake_sys_reload_controls_inproc(void) {
    @autoreleasepool {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            (void)dlopen("/System/Library/PrivateFrameworks/ChronoServices.framework/ChronoServices", RTLD_LAZY);
        });
        Class cls = NSClassFromString(@"CHSControlService");
        if (!cls) return;
        SEL shared_sel = sel_registerName("sharedInstance");
        if (![cls respondsToSelector:shared_sel]) return;
        id svc = ((id (*)(id, SEL))objc_msgSend)((id)cls, shared_sel);
        if (!svc) return;
        SEL reload_sel = sel_registerName("reloadControlsForExtension:kind:reason:");
        if (![svc respondsToSelector:reload_sel]) return;
        ((void (*)(id, SEL, id, id, id))objc_msgSend)(
            svc,
            reload_sel,
            @"com.illyism.awake.control",
            @"com.illyism.awake.control",
            @"awake"
        );
    }
}

void awake_sys_reload_control(void) {
    awake_sys_reload_controls_inproc();

    char home[PATH_MAX];
    uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
    home[hlen] = '\0';

    char user_app[PATH_MAX];
    int un = snprintf(user_app, sizeof(user_app), "%s/Applications/Awake.app/Contents/MacOS/Awake", home);
    bool has_user_app = (un > 0 && (size_t)un < sizeof(user_app));

    const char *candidates[2] = {
        "/Applications/Awake.app/Contents/MacOS/Awake",
        has_user_app ? user_app : NULL
    };
    for (int i = 0; i < 2; i++) {
        if (!candidates[i]) continue;
        struct stat st;
        if (lstat(candidates[i], &st) == 0 && !S_ISLNK(st.st_mode) && S_ISREG(st.st_mode) && access(candidates[i], X_OK) == 0) {
            char *argv[] = { (char *)candidates[i], "--reload", NULL };
            posix_spawn_file_actions_t actions;
            posix_spawn_file_actions_init(&actions);
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
            posix_spawnattr_t attr;
            posix_spawnattr_init(&attr);
            posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
            pid_t pid = 0;
            (void)posix_spawn(&pid, candidates[i], &actions, &attr, argv, environ);
            posix_spawnattr_destroy(&attr);
            posix_spawn_file_actions_destroy(&actions);
            return;
        }
    }
}

int32_t awake_sys_install_sudo_rule(void) {
    const char *tmpdir = getenv("TMPDIR");
    if (!tmpdir || tmpdir[0] != '/') tmpdir = "/tmp";
    char tmpl[PATH_MAX];
    int tn = snprintf(tmpl, sizeof(tmpl), "%s/awake-sudoers.XXXXXX", tmpdir);
    if (tn <= 0 || (size_t)tn >= sizeof(tmpl)) return -1;
    int fd = mkstemp(tmpl);
    if (fd < 0) return -1;

    const char *rule =
        "# Lets `awake` / `asleep` toggle lid sleep without a password prompt,\n"
        "# so the background watcher and the Control Center toggle can always\n"
        "# restore sleep. Only these two exact commands are allowed.\n"
        "%admin ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n";

    size_t len = strlen(rule);
    ssize_t w = write(fd, rule, len);
    close(fd);
    if (w != (ssize_t)len) {
        (void)unlink(tmpl);
        return -1;
    }

    char *visudo_argv[] = { "/usr/sbin/visudo", "-cf", tmpl, NULL };
    if (run_spawn_wait(visudo_argv, true, false, NULL, 0, NULL) != 0) {
        (void)unlink(tmpl);
        return -2;
    }

    char *install_argv[] = { "/usr/bin/sudo", "/usr/bin/install", "-m", "0440", "-o", "root", "-g", "wheel", tmpl, "/etc/sudoers.d/awake", NULL };
    int rc = run_spawn_wait(install_argv, false, false, NULL, 0, NULL);
    (void)unlink(tmpl);
    return rc == 0 ? 0 : -1;
}

int32_t awake_sys_run_passthrough_cmd(const uint8_t *packed_argv, uint64_t packed_len) {
    if (!packed_argv || packed_len == 0) return 1;
    char *copy = (char *)malloc((size_t)packed_len + 1);
    if (!copy) return 1;
    memcpy(copy, packed_argv, (size_t)packed_len);
    copy[packed_len] = '\0';

    size_t argc = 0;
    for (uint64_t i = 0; i < packed_len; i++) {
        if (copy[i] == '\0') argc++;
    }
    if (argc == 0) {
        free(copy);
        return 1;
    }

    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    if (!argv) {
        free(copy);
        return 1;
    }
    size_t idx = 0;
    char *p = copy;
    char *end = copy + packed_len;
    while (p < end && idx < argc) {
        argv[idx++] = p;
        p += strlen(p) + 1;
    }
    argv[idx] = NULL;

    sigset_t block_mask, old_mask;
    sigemptyset(&block_mask);
    sigaddset(&block_mask, SIGTERM);
    sigaddset(&block_mask, SIGINT);
    sigprocmask(SIG_BLOCK, &block_mask, &old_mask);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK);
    posix_spawnattr_setsigmask(&attr, &old_mask);

    pid_t pid = 0;
    int rc = posix_spawnp(&pid, argv[0], NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    if (rc == 0) {
        g_fg_child_pid = pid;
    }
    sigprocmask(SIG_SETMASK, &old_mask, NULL);

    free(argv);
    free(copy);
    if (rc != 0) {
        errno = rc;
        perror("awake");
        return 127;
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        g_fg_child_pid = 0;
        return 1;
    }
    g_fg_child_pid = 0;
    if (g_term_requested) return 130;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}
