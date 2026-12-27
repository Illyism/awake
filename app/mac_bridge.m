// Thin native macOS AppKit / IOKit / kqueue / ServiceManagement / AppleEvents bridge for Awake.app.
// Handles NSStatusItem, native NSMenu, IOPMrootDomain notifications, ~/.cache/awake kqueue watching,
// NSWorkspace sleep/wake hooks, awake:// Control Center handoff URLs, Launch at Login, and self-pipe wakeups.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <ServiceManagement/ServiceManagement.h>

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <spawn.h>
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

// Provided by ../src/sys_mac.m (linked via the `awake` package dep).
extern void awake_sys_lock_screen(void);
extern void awake_sys_reload_controls_inproc(void);
extern int32_t awake_sys_is_trusted_exec(const uint8_t *path_bytes, uint64_t path_len, int32_t allow_symlink);
extern uint64_t awake_sys_home_dir(uint8_t *out_buf, uint64_t out_cap);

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
};

#define CMD_Q_CAP 64

static pthread_mutex_t g_cmd_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_cmd_q[CMD_Q_CAP];
static int g_cmd_head = 0;
static int g_cmd_tail = 0;

static int g_wake_r = -1;
static int g_wake_w = -1;
static int64_t g_last_intent_ms = 0;
static bool g_centered_once = false;

static NSString *const kHideMenuBarKey = @"hideMenuBarIcon";
static NSString *const kDidConfigureLoginKey = @"didConfigureLaunchAtLogin";

static int64_t now_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}

static void post_appkit_wakeup(void) {
    dispatch_block_t block = ^{
        if (NSApp == nil) return;
        NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                         location:NSZeroPoint
                                    modifierFlags:0
                                        timestamp:0
                                     windowNumber:0
                                          context:nil
                                          subtype:0
                                            data1:0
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
    g_wake_r = fds[0];
    g_wake_w = fds[1];
    out_fds[0] = (int32_t)fds[0];
    out_fds[1] = (int32_t)fds[1];
    return 0;
}

void awake_mac_wake_pipe_close(int32_t rfd, int32_t wfd) {
    if (rfd >= 0) close(rfd);
    if (wfd >= 0) close(wfd);
    g_wake_r = -1;
    g_wake_w = -1;
}

static void push_cmd(int32_t cmd) {
    pthread_mutex_lock(&g_cmd_mu);
    int next = (g_cmd_tail + 1) % CMD_Q_CAP;
    if (next != g_cmd_head) {
        g_cmd_q[g_cmd_tail] = cmd;
        g_cmd_tail = next;
    }
    pthread_mutex_unlock(&g_cmd_mu);
    awake_mac_wake_signal(g_wake_w);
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

@interface AwakeMacBridge : NSObject <NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, assign) AwakeMenuFlags flags;
@property (nonatomic, copy) NSString *remText;
@property (nonatomic, copy) NSString *pausedReason;
@property (nonatomic, copy) NSString *lastStop;
@property (nonatomic, strong) dispatch_source_t dirSource;
@property (nonatomic, assign) IONotificationPortRef notifyPort;
@property (nonatomic, assign) io_object_t rootNote;
@end

static AwakeMacBridge *g_bridge = nil;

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
    }
    return self;
}

- (void)setupStatusItem {
    if (self.statusItem != nil) return;
    NSStatusItem *item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;
    item.menu = menu;
    self.statusItem = item;
    [self updateStatusItem];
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

- (void)menuWillOpen:(NSMenu *)menu {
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

    BOOL loginEnabled = NO;
    if (@available(macOS 13.0, *)) {
        loginEnabled = ([SMAppService mainAppService].status == SMAppServiceStatusEnabled);
    }
    NSMenuItem *loginItem = [[NSMenuItem alloc] initWithTitle:@"Launch at Login" action:@selector(onToggleLogin:) keyEquivalent:@""];
    loginItem.target = self;
    loginItem.state = loginEnabled ? NSControlStateValueOn : NSControlStateValueOff;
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

- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)reply;
    NSString *urlStr = [[event paramDescriptorForKeyword:keyDirectObject] stringValue];
    if (!urlStr) return;
    NSURLComponents *comps = [NSURLComponents componentsWithString:urlStr];
    if (!comps || ![comps.scheme.lowercaseString isEqualToString:@"awake"]) return;
    g_last_intent_ms = now_monotonic_ms();

    NSString *host = comps.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"open"]) {
        push_cmd(AWAKE_CMD_OPEN_WELCOME);
        return;
    }
    if ([host isEqualToString:@"set"]) {
        NSString *onVal = nil;
        NSString *durVal = nil;
        for (NSURLQueryItem *q in comps.queryItems) {
            if ([q.name isEqualToString:@"on"]) onVal = q.value;
            else if ([q.name isEqualToString:@"duration"]) durVal = q.value;
        }
        BOOL turnOn = [onVal isEqualToString:@"1"] || [onVal.lowercaseString isEqualToString:@"true"];
        if (!turnOn) {
            push_cmd(AWAKE_CMD_SET_OFF);
        } else if ([durVal isEqualToString:@"30m"]) {
            push_cmd(AWAKE_CMD_SET_ON_30M);
        } else if ([durVal isEqualToString:@"1h"]) {
            push_cmd(AWAKE_CMD_SET_ON_1H);
        } else if ([durVal isEqualToString:@"2h"]) {
            push_cmd(AWAKE_CMD_SET_ON_2H);
        } else if ([durVal isEqualToString:@"4h"]) {
            push_cmd(AWAKE_CMD_SET_ON_4H);
        } else {
            push_cmd(AWAKE_CMD_SET_ON_INDEF);
        }
    }
}

- (void)handleReopenEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)event;
    (void)reply;
    [self scheduleMaybeWelcome];
}

- (void)scheduleMaybeWelcome {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        int64_t elapsed = now_monotonic_ms() - g_last_intent_ms;
        if (g_last_intent_ms == 0 || elapsed > 5000) {
            if (self.statusItem == nil) {
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
                [self setupStatusItem];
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
    [nc addObserverForName:NSWorkspaceWillSleepNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *n) {
        awake_sys_lock_screen();
        push_cmd(AWAKE_CMD_WILL_SLEEP);
    }];
    [nc addObserverForName:NSWorkspaceDidWakeNotification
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

static bool is_launched_as_login_item(void) {
    NSAppleEventDescriptor *ev = [[NSAppleEventManager sharedAppleEventManager] currentAppleEvent];
    if (!ev || ev.eventID != kAEOpenApplication) return false;
    NSAppleEventDescriptor *prop = [ev paramDescriptorForKeyword:keyAEPropData];
    return prop && prop.enumCodeValue == keyAELaunchedAsLogInItem;
}

void awake_mac_init(const uint8_t *cache_bytes, uint64_t cache_len, int32_t force_welcome) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        g_bridge = [[AwakeMacBridge alloc] init];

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
            [g_bridge setupStatusItem];
        }

        NSAppleEventManager *aem = [NSAppleEventManager sharedAppleEventManager];
        [aem setEventHandler:g_bridge
                 andSelector:@selector(handleGetURLEvent:withReplyEvent:)
               forEventClass:kInternetEventClass
                  andEventID:kAEGetURL];
        [aem setEventHandler:g_bridge
                 andSelector:@selector(handleReopenEvent:withReplyEvent:)
               forEventClass:kCoreEventClass
                  andEventID:kAEReopenApplication];

        NSString *cachePath = [[NSString alloc] initWithBytes:cache_bytes length:(NSUInteger)cache_len encoding:NSUTF8StringEncoding];
        if (cachePath.length > 0) {
            [g_bridge observeCacheDir:cachePath];
        }
        [g_bridge observeClamshell];
        [g_bridge observeWorkspace];

        if (force_welcome) {
            if (g_bridge.statusItem == nil) {
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kHideMenuBarKey];
                [g_bridge setupStatusItem];
            }
            push_cmd(AWAKE_CMD_OPEN_WELCOME);
        } else if (!is_launched_as_login_item() && [[NSProcessInfo processInfo] systemUptime] > 180.0) {
            [g_bridge scheduleMaybeWelcome];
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
            if (e.type == NSEventTypeApplicationDefined) {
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
        if (!g_bridge) return;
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
        g_bridge.remText = (rem_bytes && rem_len > 0)
            ? [[NSString alloc] initWithBytes:rem_bytes length:(NSUInteger)rem_len encoding:NSUTF8StringEncoding]
            : @"";
        g_bridge.pausedReason = (paused_bytes && paused_len > 0)
            ? [[NSString alloc] initWithBytes:paused_bytes length:(NSUInteger)paused_len encoding:NSUTF8StringEncoding]
            : @"";
        g_bridge.lastStop = (last_bytes && last_len > 0)
            ? [[NSString alloc] initWithBytes:last_bytes length:(NSUInteger)last_len encoding:NSUTF8StringEncoding]
            : @"";
        [g_bridge updateStatusItem];
    }
}

void awake_mac_enforce_accessory_and_front(int32_t bring_front) {
    @autoreleasepool {
        if (!NSApp) return;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        if (!bring_front) {
            g_centered_once = false;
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
            if (!win.isVisible && win.title.length == 0) continue;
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
        [g_bridge setupStatusItem];
    }
}

void awake_mac_reload_controls(int32_t pump_ms) {
    @autoreleasepool {
        awake_sys_reload_controls_inproc();
        if (pump_ms > 0) {
            NSDate *until = [NSDate dateWithTimeIntervalSinceNow:(double)pump_ms / 1000.0];
            [[NSRunLoop mainRunLoop] runUntilDate:until];
        }
    }
}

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
    snprintf(local_bin, sizeof(local_bin), "%s/.local/bin/awake", home);
    const char *cands[3] = {
        local_bin,
        "/opt/homebrew/bin/awake",
        "/usr/local/bin/awake",
    };
    for (int i = 0; i < 3; i++) {
        if (access(cands[i], X_OK) == 0) return 1;
    }
    return 0;
}

static bool resolve_cli_path(char *out_path, size_t out_cap) {
    @autoreleasepool {
        char home[PATH_MAX];
        uint64_t hlen = awake_sys_home_dir((uint8_t *)home, sizeof(home) - 1);
        home[hlen] = '\0';

        NSString *bundled = [[NSBundle mainBundle] pathForResource:@"awake" ofType:nil];
        char local_bin[PATH_MAX];
        snprintf(local_bin, sizeof(local_bin), "%s/.local/bin/awake", home);

        const char *cands[4] = {
            bundled ? bundled.UTF8String : NULL,
            local_bin,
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

int32_t awake_mac_run_cli(const uint8_t *arg_bytes, uint64_t arg_len) {
    char cli[PATH_MAX];
    if (!resolve_cli_path(cli, sizeof(cli))) return -1;

    char arg_buf[256];
    bool has_arg = (arg_bytes && arg_len > 0 && arg_len < sizeof(arg_buf));
    if (has_arg) {
        memcpy(arg_buf, arg_bytes, (size_t)arg_len);
        arg_buf[arg_len] = '\0';
    }

    char *argv[3];
    argv[0] = cli;
    if (has_arg) {
        argv[1] = arg_buf;
        argv[2] = NULL;
    } else {
        argv[1] = NULL;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, cli, &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return -1;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
}

int32_t awake_mac_install_sudo_interactive(void) {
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

    pid_t pid = 0;
    int rc = posix_spawn(&pid, "/usr/bin/osascript", &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) return 0;

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return 0;
    }
    return (WIFEXITED(status) && WEXITSTATUS(status) == 0 && awake_mac_is_sudo_installed()) ? 1 : 0;
}

int32_t awake_mac_install_cli_symlinks(void) {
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
