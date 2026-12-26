#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#import <sys/stat.h>
#import <unistd.h>
#import <math.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <spawn.h>
#import <stdlib.h>
#import <crt_externs.h>
#import "muse_proxy.h"
#import "muse_usage.h"
#import "muse_fullscreen.h"
#import "muse_gestures.h"

// Single-app Muse multi-account support for Reynard (Gecko) on iOS 14+.
//
// Each account ("slot") gets its own Gecko profile root through MOZ_APP_DATA /
// MOZ_LOCAL_APP_DATA, plus its own Reynard AppData directory (tabs/history).
// The active slot is chosen in the in-app account drawer and takes effect
// after the app is relaunched.

static NSString * const kMDActiveSlotKey = @"musedock.activeSlot";
static const NSInteger kMDSlotCount = 10;
static CFAbsoluteTime gMDProcessStartTime = 0;

// Palette aligned with MuseLauncher (dark).
static UIColor *MDColorHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

static UIColor *MDAdaptiveColor(uint32_t lightHex, uint32_t darkHex) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return MDColorHex(tc.userInterfaceStyle == UIUserInterfaceStyleDark ? darkHex : lightHex, 1.0);
    }];
}

#define MD_BG            0x0D0E11
#define MD_DRAWER_BG     0x121419
#define MD_CARD_BG       0x1D1F24
#define MD_TEXT_PRIMARY  0xE9EBEE
#define MD_TEXT_MUTED    0x8A9099
#define MD_TEXT_DIM      0x686E78
#define MD_ICON_PRIMARY  0xAEB4BD
#define MD_BLUE          0x3D7FFF
#define MD_GREEN         0x34C759
#define MD_LINE          0x23262D
#define MD_ROW_ACTIVE    0x1B2740
#define MD_TILE_BG       0x252932
#define MD_FAB_BG        0x1A1F2A

#include <errno.h>

static NSString *MDLogPath(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"MuseDock"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"relaunch.log"];
}

void MDLogRelaunch(NSString *line) {
    if (line.length == 0) {
        return;
    }
    @try {
        NSString *path = MDLogPath();
        double ts = [[NSDate date] timeIntervalSince1970];
        NSString *text = [NSString stringWithFormat:@"[%.3f] %@\n", ts, line];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            return;
        }
        @try {
            unsigned long long size = [fh seekToEndOfFile];
            if (size > 12000) {
                [fh truncateFileAtOffset:0];
                [fh seekToFileOffset:0];
            }
            [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        } @finally {
            [fh closeFile];
        }
    } @catch (__unused NSException *e) {
    }
}

static NSString *MDReadRelaunchLog(void) {
    NSString *text = [NSString stringWithContentsOfFile:MDLogPath() encoding:NSUTF8StringEncoding error:nil];
    if (text.length == 0) {
        return @"暂无重开日志。";
    }
    if (text.length > 4000) {
        text = [text substringFromIndex:text.length - 4000];
    }
    return text;
}

static BOOL MDLaunchSelfViaWorkspace(void) {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) {
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    if (!workspaceClass) {
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    id workspace = nil;
    if (workspaceClass && [workspaceClass respondsToSelector:@selector(defaultWorkspace)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        workspace = [(id)workspaceClass performSelector:@selector(defaultWorkspace)];
#pragma clang diagnostic pop
    }
    BOOL requested = NO;
    if (workspace && bundleID.length > 0) {
        SEL openSelector = NSSelectorFromString(@"openApplicationWithBundleID:");
        if ([workspace respondsToSelector:openSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [(id)workspace performSelector:openSelector withObject:bundleID];
#pragma clang diagnostic pop
            requested = YES;
        }
    }
    if (!requested && bundleID.length > 0) {
        void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        if (sbs) {
            typedef int (*MDLaunchFn)(CFStringRef, Boolean);
            MDLaunchFn launch = (MDLaunchFn)dlsym(sbs, "SBSLaunchApplicationWithIdentifier");
            if (launch) {
                launch((__bridge CFStringRef)bundleID, false);
                requested = YES;
            }
        }
    }
    return requested;
}

// Runs in the short-lived child process spawned from the same executable:
// wait for the parent to finish exiting, ask LaunchServices/SpringBoard to
// launch the app again, then leave. This avoids the "call open while still
// foreground then exit" race that leaves the user on the home screen.
static void MDRelaunchHelperRun(void) {
    pid_t appPID = getppid();
    MDLogRelaunch([NSString stringWithFormat:@"selfhelper: start pid=%d apppid=%d", getpid(), appPID]);
    if (appPID > 1) {
        for (int i = 0; i < 60; i++) {
            usleep(100000);
            if (getppid() != appPID) {
                break;
            }
        }
    }
    usleep(700000);
    for (int i = 0; i < 4; i++) {
        MDLogRelaunch([NSString stringWithFormat:@"selfhelper: attempt=%d", i]);
        MDLaunchSelfViaWorkspace();
        usleep(800000);
    }
    _exit(0);
}

static void MDRelaunchApplication(void) {
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bundleID = [bundle bundleIdentifier];
    if (bundleID.length == 0) {
        bundleID = @"com.haha1314521.musedock";
    }
    char **envp = *_NSGetEnviron();
    NSString *logPath = MDLogPath();
    MDLogRelaunch([NSString stringWithFormat:@"main: relaunch requested pid=%d bundle=%@", getpid(), bundleID]);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    // Preferred: a tiny standalone helper executable inside the app bundle.
    // Running a separate binary avoids being treated as the app process itself
    // while asking SpringBoard / LaunchServices to reopen the app.
    NSString *helper = [bundle.bundlePath stringByAppendingPathComponent:@"muse-relaunch-helper"];
    if ([[NSFileManager defaultManager] isExecutableFileAtPath:helper]) {
        chmod(helper.fileSystemRepresentation, 0755);
        char *const helperArgv[] = {
            (char *)helper.fileSystemRepresentation,
            (char *)bundleID.fileSystemRepresentation,
            (char *)logPath.fileSystemRepresentation,
            NULL
        };
        pid_t pid = 0;
        int rc = posix_spawn(&pid, helper.fileSystemRepresentation, NULL, &attr, helperArgv, envp);
        MDLogRelaunch([NSString stringWithFormat:@"main: helper spawn rc=%d errno=%d pid=%d", rc, errno, pid]);
        if (rc == 0) {
            posix_spawnattr_destroy(&attr);
            // _exit skips Gecko/C++ teardown so SpringBoard sees the app leave
            // immediately; the helper waits for our PID to disappear first.
            _exit(0);
        }
    } else {
        MDLogRelaunch(@"main: helper missing or not executable");
    }

    NSString *executable = [bundle executablePath];
    if (executable.length > 0) {
        setenv("MUSEDOCK_RELAUNCHER", "1", 1);
        char *const argv[] = {(char *)executable.fileSystemRepresentation, NULL};
        pid_t pid = 0;
        int rc = posix_spawn(&pid, executable.fileSystemRepresentation, NULL, &attr, argv, envp);
        unsetenv("MUSEDOCK_RELAUNCHER");
        MDLogRelaunch([NSString stringWithFormat:@"main: self-helper spawn rc=%d errno=%d pid=%d", rc, errno, pid]);
        if (rc == 0) {
            posix_spawnattr_destroy(&attr);
            _exit(0);
        }
    }
    posix_spawnattr_destroy(&attr);
    MDLogRelaunch(@"main: falling back to direct workspace launch");
    MDLaunchSelfViaWorkspace();
    _exit(0);
}

static UIWindow *MDMainReynardWindowForFocus(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.windowLevel > UIWindowLevelNormal) {
                continue;
            }
            UIViewController *vc = window.rootViewController;
            if ([NSStringFromClass([vc class]) containsString:@"BrowserViewController"]) {
                return window;
            }
        }
    }
    return nil;
}

static UIWindow *MDOverlayWindowForFocus(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.windowLevel <= UIWindowLevelNormal) {
                continue;
            }
            UIViewController *vc = window.rootViewController;
            if ([NSStringFromClass([vc class]) containsString:@"MDRootController"]) {
                return window;
            }
        }
    }
    return nil;
}

static BOOL MDOverlayHasPresentedViewController(void) {
    UIWindow *window = MDOverlayWindowForFocus();
    return window != nil && window.rootViewController.presentedViewController != nil;
}

// Gecko/Reynard only restores web-content keyboard focus when its own window
// is the key window. Keep the main browser window key while no overlay sheet
// is presented so tapping inputs on login/Muse can raise the keyboard.
static void MDEnsureMainReynardWindowIsKey(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDEnsureMainReynardWindowIsKey();
        });
        return;
    }
    UIWindow *overlay = MDOverlayWindowForFocus();
    if (overlay && overlay.rootViewController.presentedViewController) {
        if (!overlay.isKeyWindow) {
            [overlay makeKeyWindow];
        }
        return;
    }
    UIWindow *mainWindow = MDMainReynardWindowForFocus();
    if (mainWindow && !mainWindow.isKeyWindow) {
        [mainWindow makeKeyWindow];
    }
}

static void MDApplyStoredAppearance(void) {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"musedock.appearance"];
    UIUserInterfaceStyle style = UIUserInterfaceStyleUnspecified;
    if ([mode isEqualToString:@"light"]) {
        style = UIUserInterfaceStyleLight;
    } else if ([mode isEqualToString:@"dark"]) {
        style = UIUserInterfaceStyleDark;
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            window.overrideUserInterfaceStyle = style;
        }
    }
}

static UIColor *MDColorFromHexString(NSString *hex, CGFloat alpha) {
    NSString *clean = [[(hex ?: @"") stringByReplacingOccurrencesOfString:@"#" withString:@""] uppercaseString];
    unsigned int value = 0x3D7FFF;
    if (clean.length == 6) {
        NSScanner *scanner = [NSScanner scannerWithString:clean];
        unsigned int parsed = 0;
        if ([scanner scanHexInt:&parsed]) {
            value = parsed;
        }
    }
    return MDColorHex(value, alpha);
}

static BOOL MDEnsureDirectory(NSString *path);
static NSString * const MDStoreDidChangeNotification = @"MuseDockStoreDidChange";

static NSInteger MDClampSlot(NSInteger slot) {
    if (slot < 1 || slot > kMDSlotCount) {
        return 1;
    }
    return slot;
}

@interface MDStore : NSObject
@property (nonatomic, readonly) NSInteger activeSlot;
@property (nonatomic, readonly) NSString *applicationSupportPath;
+ (instancetype)shared;
- (NSArray<NSNumber *> *)slotIDs;
- (BOOL)canAddSlot;
- (NSInteger)addSlot;
- (NSString *)slotRootPath:(NSInteger)slot;
- (NSString *)nameForSlot:(NSInteger)slot;
- (NSString *)noteForSlot:(NSInteger)slot;
- (NSString *)glyphForSlot:(NSInteger)slot name:(NSString *)name;
- (void)setName:(NSString *)name forSlot:(NSInteger)slot;
- (NSString *)accentHexForSlot:(NSInteger)slot;
- (void)setAccentHex:(NSString *)hex forSlot:(NSInteger)slot;
- (NSString *)avatarPathForSlot:(NSInteger)slot;
- (nullable UIImage *)avatarImageForSlot:(NSInteger)slot;
- (void)saveAvatarImage:(nullable UIImage *)image forSlot:(NSInteger)slot;
- (NSString *)appearanceMode;
- (void)setAppearanceMode:(NSString *)mode;
- (void)clearCacheForSlot:(NSInteger)slot;
- (void)scheduleClearAllCaches;
- (void)applyPendingCacheClearForSlot:(NSInteger)slot;
- (unsigned long long)totalCacheBytes;
- (void)removeSlot:(NSInteger)slot;
- (void)setActiveSlot:(NSInteger)slot;
@end

@implementation MDStore

+ (instancetype)shared {
    static MDStore *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MDStore alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        NSString *base = paths.firstObject;
        if (base.length == 0) {
            base = [NSTemporaryDirectory() stringByAppendingPathComponent:@"MuseDock"];
        }
        _applicationSupportPath = [base copy];
    }
    return self;
}

- (NSArray<NSNumber *> *)slotIDs {
    NSArray *raw = [[NSUserDefaults standardUserDefaults] arrayForKey:@"musedock.slots"];
    NSMutableArray<NSNumber *> *slots = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in raw) {
            NSInteger value = [item integerValue];
            if (value >= 1 && value <= kMDSlotCount && ![slots containsObject:@(value)]) {
                [slots addObject:@(value)];
            }
        }
    }
    if (slots.count == 0) {
        [slots addObject:@1];
    }
    return slots;
}

- (BOOL)canAddSlot {
    return [self slotIDs].count < (NSUInteger)kMDSlotCount;
}

- (NSInteger)addSlot {
    NSArray<NSNumber *> *slots = [self slotIDs];
    if (slots.count >= (NSUInteger)kMDSlotCount) {
        return 0;
    }
    for (NSInteger candidate = 1; candidate <= kMDSlotCount; candidate++) {
        if (![slots containsObject:@(candidate)]) {
            NSMutableArray<NSNumber *> *next = [slots mutableCopy];
            [next addObject:@(candidate)];
            [next sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                return [a compare:b];
            }];
            NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
            [defaults setObject:next forKey:@"musedock.slots"];
            // A deleted slot id can be reused. Clear all per-slot keys and any
            // leftover directory so the new account is truly brand-new.
            [self clearSlotState:candidate];
            [defaults synchronize];
            return candidate;
        }
    }
    return 0;
}

- (NSInteger)activeSlot {
    NSInteger slot = MDClampSlot([[NSUserDefaults standardUserDefaults] integerForKey:kMDActiveSlotKey]);
    NSArray<NSNumber *> *slots = [self slotIDs];
    if ([slots containsObject:@(slot)]) {
        return slot;
    }
    return slots.firstObject.integerValue;
}

- (void)setActiveSlot:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:MDClampSlot(slot) forKey:kMDActiveSlotKey];
    [defaults synchronize];
}

- (NSString *)slotRootPath:(NSInteger)slot {
    return [[self.applicationSupportPath stringByAppendingPathComponent:@"MuseDock"]
            stringByAppendingPathComponent:[NSString stringWithFormat:@"slot%ld", (long)MDClampSlot(slot)]];
}

- (NSString *)nameForSlot:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.name.%ld", (long)slot];
    NSString *name = [defaults stringForKey:key];
    if (name.length > 0) {
        return name;
    }
    // 未手动改名时，用从 Muse 账号资料 (/api/session) 读到的名称。
    NSString *autoKey = [NSString stringWithFormat:@"musedock.autoName.%ld", (long)slot];
    NSString *autoName = [defaults stringForKey:autoKey];
    if (autoName.length > 0) {
        return autoName;
    }
    return [NSString stringWithFormat:@"Muse 账号 %ld", (long)slot];
}

- (NSString *)noteForSlot:(NSInteger)slot {
    NSString *key = [NSString stringWithFormat:@"musedock.note.%ld", (long)slot];
    NSString *note = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    return note ?: @"";
}

- (NSString *)glyphForSlot:(NSInteger)slot name:(NSString *)name {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        return [NSString stringWithFormat:@"%ld", (long)slot];
    }
    if ([trimmed hasPrefix:@"Muse 账号 "]) {
        return [NSString stringWithFormat:@"%ld", (long)slot];
    }
    NSRange range = [trimmed rangeOfComposedCharacterSequenceAtIndex:0];
    return [trimmed substringWithRange:range];
}

- (void)setName:(NSString *)name forSlot:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.name.%ld", (long)slot];
    if (name.length == 0) {
        [defaults removeObjectForKey:key];
    } else {
        [defaults setObject:name forKey:key];
    }
    [defaults synchronize];
}

- (NSString *)accentHexForSlot:(NSInteger)slot {
    NSArray<NSString *> *palette = @[@"3D7FFF", @"34C759", @"AF52DE", @"FF9F0A", @"FF375F",
                                     @"5AC8FA", @"FFD60A", @"FF453A", @"30D158", @"64D2FF"];
    NSString *key = [NSString stringWithFormat:@"musedock.accent.%ld", (long)slot];
    NSString *value = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    if (value.length == 6) {
        return value;
    }
    NSUInteger idx = (NSUInteger)MAX(0, slot - 1) % palette.count;
    return palette[idx];
}

- (void)setAccentHex:(NSString *)hex forSlot:(NSInteger)slot {
    NSString *key = [NSString stringWithFormat:@"musedock.accent.%ld", (long)slot];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *clean = [[hex stringByReplacingOccurrencesOfString:@"#" withString:@""] uppercaseString];
    if (clean.length == 6) {
        [defaults setObject:clean forKey:key];
    } else {
        [defaults removeObjectForKey:key];
    }
    [defaults synchronize];
}

- (NSString *)avatarPathForSlot:(NSInteger)slot {
    return [[self slotRootPath:slot] stringByAppendingPathComponent:@"avatar.jpg"];
}

- (nullable UIImage *)avatarImageForSlot:(NSInteger)slot {
    NSString *path = [self avatarPathForSlot:slot];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        // 未手动选过头像时，回退到从 Muse 账号资料自动下载的头像。
        path = [[self slotRootPath:slot] stringByAppendingPathComponent:@"autoavatar.jpg"];
        if (![fm fileExistsAtPath:path]) {
            return nil;
        }
    }
    return [UIImage imageWithContentsOfFile:path];
}

- (void)saveAvatarImage:(nullable UIImage *)image forSlot:(NSInteger)slot {
    NSString *path = [self avatarPathForSlot:slot];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!image) {
        [fm removeItemAtPath:path error:nil];
        return;
    }
    MDEnsureDirectory([path stringByDeletingLastPathComponent]);
    // Normalize to a square so the circular avatar crop is consistent.
    CGFloat side = MIN(image.size.width, image.size.height);
    CGRect crop = CGRectMake((image.size.width - side) / 2.0, (image.size.height - side) / 2.0, side, side);
    UIImage *squared = image;
    if (side > 0 && image.CGImage) {
        CGImageRef cg = CGImageCreateWithImageInRect(image.CGImage, crop);
        if (cg) {
            squared = [UIImage imageWithCGImage:cg scale:image.scale orientation:image.imageOrientation];
            CGImageRelease(cg);
        }
    }
    NSData *data = UIImageJPEGRepresentation(squared, 0.85);
    [data writeToFile:path atomically:YES];
}

- (NSString *)appearanceMode {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:@"musedock.appearance"];
    if ([mode isEqualToString:@"light"] || [mode isEqualToString:@"dark"]) {
        return mode;
    }
    return @"system";
}

- (void)setAppearanceMode:(NSString *)mode {
    NSString *clean = [mode isEqualToString:@"light"] || [mode isEqualToString:@"dark"] ? mode : @"system";
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:clean forKey:@"musedock.appearance"];
    [defaults synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MuseDockAppearanceDidChange" object:nil];
}

- (unsigned long long)cacheBytesForSlot:(NSInteger)slot {
    NSString *root = [self slotRootPath:slot];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSSet<NSString *> *cacheNames = [NSSet setWithArray:@[@"cache2", @"startupCache", @"shader-cache",
                                                          @"media-cache", @"safebrowsing", @"thumbnails"]];
    unsigned long long total = 0;
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:root];
    for (NSString *relative in enumerator) {
        NSString *full = [root stringByAppendingPathComponent:relative];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir && [cacheNames containsObject:full.lastPathComponent]) {
            NSDirectoryEnumerator<NSString *> *sub = [fm enumeratorAtPath:full];
            for (NSString *subRelative in sub) {
                NSString *subFull = [full stringByAppendingPathComponent:subRelative];
                NSNumber *size = [[fm attributesOfItemAtPath:subFull error:nil] objectForKey:NSFileSize];
                total += size.unsignedLongLongValue;
            }
            [enumerator skipDescendants];
        }
    }
    return total;
}

- (unsigned long long)totalCacheBytes {
    unsigned long long total = 0;
    for (NSNumber *number in [self slotIDs]) {
        total += [self cacheBytesForSlot:number.integerValue];
    }
    return total;
}

- (void)clearCacheDirsForSlot:(NSInteger)slot {
    NSString *root = [self slotRootPath:slot];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSSet<NSString *> *cacheNames = [NSSet setWithArray:@[@"cache2", @"startupCache", @"shader-cache",
                                                          @"media-cache", @"safebrowsing", @"thumbnails"]];
    NSDirectoryEnumerator<NSString *> *enumerator = [fm enumeratorAtPath:root];
    for (NSString *relative in enumerator) {
        NSString *full = [root stringByAppendingPathComponent:relative];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir && [cacheNames containsObject:full.lastPathComponent]) {
            [fm removeItemAtPath:full error:nil];
            [enumerator skipDescendants];
        }
    }
}

- (void)clearCacheForSlot:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.clearCacheOnLaunch.%ld", (long)slot];
    if (slot == [self activeSlot]) {
        [defaults setBool:YES forKey:key];
        [defaults synchronize];
        return;
    }
    [self clearCacheDirsForSlot:slot];
}

- (void)scheduleClearAllCaches {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSNumber *number in [self slotIDs]) {
        NSInteger slot = number.integerValue;
        if (slot == [self activeSlot]) {
            NSString *key = [NSString stringWithFormat:@"musedock.clearCacheOnLaunch.%ld", (long)slot];
            [defaults setBool:YES forKey:key];
        } else {
            [self clearCacheDirsForSlot:slot];
        }
    }
    [defaults synchronize];
}

- (void)applyPendingCacheClearForSlot:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.clearCacheOnLaunch.%ld", (long)slot];
    if (![defaults boolForKey:key]) {
        return;
    }
    [defaults removeObjectForKey:key];
    [defaults synchronize];
    [self clearCacheDirsForSlot:slot];
}

- (void)clearSlotState:(NSInteger)slot {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray<NSString *> *suffixes = @[@"name", @"autoName", @"autoAvatarURL", @"note", @"accent",
                                      @"bootstrapURL", @"usage.value", @"usage.has",
                                      @"online.value", @"online.has", @"pageOpened",
                                      @"profileResetVersion", @"clearCacheOnLaunch"];
    for (NSString *suffix in suffixes) {
        [defaults removeObjectForKey:[NSString stringWithFormat:@"musedock.%@.%ld", suffix, (long)slot]];
    }
    // Also sweep every musedock.*.<slot> key, including any per-slot keys
    // added by future/older builds.
    NSDictionary *allDefaults = [defaults dictionaryRepresentation];
    NSString *slotSuffix = [NSString stringWithFormat:@".%ld", (long)slot];
    for (NSString *key in allDefaults.allKeys) {
        if ([key hasPrefix:@"musedock."] && [key hasSuffix:slotSuffix]) {
            [defaults removeObjectForKey:key];
        }
    }
    [defaults synchronize];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = [self slotRootPath:slot];
    if ([fm fileExistsAtPath:root]) {
        NSError *rmError = nil;
        if (![fm removeItemAtPath:root error:&rmError]) {
            MDLogRelaunch([NSString stringWithFormat:@"main: clearSlotState remove root failed slot=%ld err=%@",
                           (long)slot, rmError.localizedDescription ?: @"unknown"]);
            [fm removeItemAtPath:root error:nil];
        }
    }
    // Remove global per-slot symlink if it still points into this slot, so a
    // dangling/stale AppData cannot be reused by the next slot id reuse.
    NSString *appSupport = self.applicationSupportPath;
    NSString *appDataLink = [appSupport stringByAppendingPathComponent:@"AppData"];
    struct stat st;
    if (lstat(appDataLink.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode)) {
        NSString *dest = [fm destinationOfSymbolicLinkAtPath:appDataLink error:nil];
        NSString *marker = [NSString stringWithFormat:@"/MuseDock/slot%ld/", (long)slot];
        if (dest.length > 0 && [dest containsString:marker]) {
            [fm removeItemAtPath:appDataLink error:nil];
            MDLogRelaunch([NSString stringWithFormat:@"main: clearSlotState removed appdata symlink for slot=%ld", (long)slot]);
        }
    }
    NSString *legacy = [[appSupport stringByAppendingPathComponent:@"MuseDock"]
                        stringByAppendingPathComponent:[NSString stringWithFormat:@"legacy-AppData-%ld", (long)slot]];
    if ([fm fileExistsAtPath:legacy]) {
        [fm removeItemAtPath:legacy error:nil];
    }
}

- (void)removeSlot:(NSInteger)slot {
    NSArray<NSNumber *> *slots = [self slotIDs];
    if (slots.count <= 1 || ![slots containsObject:@(slot)]) {
        return;
    }
    NSMutableArray<NSNumber *> *next = [slots mutableCopy];
    [next removeObject:@(slot)];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:next forKey:@"musedock.slots"];
    if ([self activeSlot] == slot) {
        [self setActiveSlot:next.firstObject.integerValue];
    }
    [self clearSlotState:slot];
    [[NSNotificationCenter defaultCenter] postNotificationName:MDStoreDidChangeNotification object:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:MDStoreDidChangeNotification object:nil];
    });
}

@end

static BOOL MDEnsureDirectory(NSString *path) {
    return [[NSFileManager defaultManager] createDirectoryAtPath:path
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
}

// A brand-new account slot starts with an empty Gecko profile, so the first
// login page pays for profile bootstrap, built-in extension setup and startup
// script compilation. Seed those reusable (non-credential) pieces from an
// already initialized slot: prefs/UI/extension metadata and startupCache only.
// Cookies, storage, history, sessionstore and cache2 are never copied, so the
// new account stays completely logged out and isolated.
static NSString *MDSlotPathMarker(NSInteger slot) {
    return [NSString stringWithFormat:@"MuseDock/slot%ld/", (long)slot];
}

static BOOL MDDataContainsMarker(NSData *data, NSString *marker) {
    if (data.length == 0 || marker.length == 0) {
        return NO;
    }
    NSData *needle = [marker dataUsingEncoding:NSUTF8StringEncoding];
    return [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static BOOL MDSlotProfileHasHatchSession(NSString *dataRoot) {
    NSString *profile = MDResolveProfileDirectory(dataRoot, NO);
    if (profile.length == 0) {
        return NO;
    }
    for (NSString *name in @[@"cookies.sqlite", @"cookies.sqlite-wal"]) {
        NSData *data = [NSData dataWithContentsOfFile:[profile stringByAppendingPathComponent:name]];
        if (MDDataContainsMarker(data, @"hatch_sess")) {
            return YES;
        }
    }
    return NO;
}

static BOOL MDSlotProfileExtensionStateHealthy(NSInteger slot, NSString *dataRoot, NSInteger *foreignSlot) {
    if (foreignSlot) {
        *foreignSlot = 0;
    }
    NSString *profile = MDResolveProfileDirectory(dataRoot, NO);
    if (profile.length == 0) {
        return NO;
    }
    NSString *jsonPath = [profile stringByAppendingPathComponent:@"extensions.json"];
    NSData *jsonData = [NSData dataWithContentsOfFile:jsonPath];
    if (jsonData.length == 0) {
        return NO;
    }
    NSString *text = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    if (text.length == 0) {
        return NO;
    }
    if (![text containsString:MDSlotPathMarker(slot)]) {
        for (NSInteger candidate = 1; candidate <= kMDSlotCount; candidate++) {
            if (candidate != slot && [text containsString:MDSlotPathMarker(candidate)]) {
                if (foreignSlot) {
                    *foreignSlot = candidate;
                }
                break;
            }
        }
        return NO;
    }
    NSString *extensionsDir = [profile stringByAppendingPathComponent:@"extensions"];
    BOOL isDir = NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:extensionsDir isDirectory:&isDir] && isDir;
}

static void MDMoveProfileAside(NSInteger slot, NSString *dataRoot, NSString *localRoot, NSString *reason) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *stamp = [NSString stringWithFormat:@"%.0f", CFAbsoluteTimeGetCurrent() * 1000.0];
    NSString *suffix = [@"musedock-reset-" stringByAppendingString:stamp];
    NSString *dataBackup = [dataRoot stringByAppendingPathExtension:suffix];
    NSString *localBackup = [localRoot stringByAppendingPathExtension:suffix];
    BOOL movedData = NO;
    if ([fm fileExistsAtPath:dataRoot] && [fm moveItemAtPath:dataRoot toPath:dataBackup error:nil]) {
        movedData = YES;
    }
    if ([fm fileExistsAtPath:localRoot]) {
        [fm moveItemAtPath:localRoot toPath:localBackup error:nil];
    }
    // A reset profile must not restore the stuck account's old tabs/session
    // state from its per-slot AppData either. Move it aside too so Reynard
    // starts from the same blank state as a brand-new account.
    NSString *slotRoot = [[MDStore shared] slotRootPath:slot];
    NSString *appData = [slotRoot stringByAppendingPathComponent:@"AppData"];
    NSString *appDataBackup = [[slotRoot stringByAppendingPathComponent:@"AppData"] stringByAppendingPathExtension:suffix];
    BOOL movedAppData = NO;
    if ([fm fileExistsAtPath:appData] && [fm moveItemAtPath:appData toPath:appDataBackup error:nil]) {
        movedAppData = YES;
    }
    MDLogRelaunch([NSString stringWithFormat:@"main: reset slot profile slot=%ld reason=%@ moved_data=%d moved_appdata=%d backup=%@",
                   (long)slot, reason, movedData ? 1 : 0, movedAppData ? 1 : 0, dataBackup.lastPathComponent]);
}

static BOOL MDRestoreExtensionStateFromHealthySlot(NSInteger slot, NSString *destDataRoot) {
    MDStore *store = [MDStore shared];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *destProfile = MDResolveProfileDirectory(destDataRoot, YES);
    if (destProfile.length == 0) {
        return NO;
    }
    for (NSNumber *number in [store slotIDs]) {
        NSInteger sourceSlot = number.integerValue;
        if (sourceSlot == slot) {
            continue;
        }
        NSString *sourceData = [[store slotRootPath:sourceSlot] stringByAppendingPathComponent:@"data/.mozilla/firefox"];
        NSInteger foreign = 0;
        if (!MDSlotProfileExtensionStateHealthy(sourceSlot, sourceData, &foreign)) {
            continue;
        }
        NSString *sourceProfile = MDResolveProfileDirectory(sourceData, NO);
        if (sourceProfile.length == 0) {
            continue;
        }
        NSString *sourceJson = [sourceProfile stringByAppendingPathComponent:@"extensions.json"];
        NSData *sourceDataJSON = [NSData dataWithContentsOfFile:sourceJson];
        NSString *text = sourceDataJSON ? [[NSString alloc] initWithData:sourceDataJSON encoding:NSUTF8StringEncoding] : nil;
        if (text.length == 0) {
            continue;
        }
        NSString *rewritten = [text stringByReplacingOccurrencesOfString:MDSlotPathMarker(sourceSlot)
                                                                withString:MDSlotPathMarker(slot)];
        NSString *destJson = [destProfile stringByAppendingPathComponent:@"extensions.json"];
        if (![rewritten writeToFile:destJson atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            continue;
        }
        NSString *destExtensions = [destProfile stringByAppendingPathComponent:@"extensions"];
        [fm removeItemAtPath:destExtensions error:nil];
        if (![fm copyItemAtPath:[sourceProfile stringByAppendingPathComponent:@"extensions"]
                         toPath:destExtensions error:nil]) {
            continue;
        }
        MDLogRelaunch([NSString stringWithFormat:@"main: restored extension state slot=%ld from=%ld",
                       (long)slot, (long)sourceSlot]);
        return YES;
    }
    return NO;
}

static void MDRepairSlotProfile(NSInteger slot) {
    // v3.2.7-v3.3.1 copied another account's profile into new slots; add-on
    // metadata kept the source slot absolute path, so readerview/content
    // script never started and the native loading overlay stayed forever.
    // v3.3.1 also removed extensions for profiles whose extension metadata it
    // misjudged. Repair before Gecko starts:
    //   - never/logged-out profile that is damaged or was opened under an
    //     older build -> move old profile aside, let Gecko create a clean one;
    //   - logged-in profile with damaged extension metadata -> restore
    //     readerview state from a healthy slot with paths rewritten.
    // A logged-in healthy profile is never modified.
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *openedKey = [NSString stringWithFormat:@"musedock.pageOpened.%ld", (long)slot];
    NSString *versionKey = [NSString stringWithFormat:@"musedock.profileResetVersion.%ld", (long)slot];
    NSInteger currentVersion = [defaults integerForKey:versionKey];
    MDStore *store = [MDStore shared];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *slotRoot = [store slotRootPath:slot];
    NSString *dataRoot = [slotRoot stringByAppendingPathComponent:@"data/.mozilla/firefox"];
    NSString *localRoot = [slotRoot stringByAppendingPathComponent:@"local/.mozilla/firefox"];
    NSString *prefs = [dataRoot stringByAppendingPathComponent:@"prefs.js"];
    NSString *ini = [dataRoot stringByAppendingPathComponent:@"profiles.ini"];
    BOOL hasProfile = [fm fileExistsAtPath:prefs] || [fm fileExistsAtPath:ini];
    // Migration is one-shot per slot. After v5, skip all profile/cookie I/O
    // on later launches (hot path before Gecko starts).
    if (currentVersion >= 5) {
        return;
    }
    if (currentVersion == 4) {
        // v5 migration for delete+re-add of a used slot under older builds:
        // old removeSlot left pageOpened.<slot>=true (and auto-name/etc), so
        // the re-added slot skipped MDScheduleInitialURL and never opened
        // https://muse.ai/. When the new profile has no prefs.js yet (never
        // initialized) or the slot root vanished, clear the stale flag once.
        if (!hasProfile || ![fm fileExistsAtPath:prefs]) {
            [defaults setBool:NO forKey:openedKey];
            [defaults removeObjectForKey:[NSString stringWithFormat:@"musedock.autoName.%ld", (long)slot]];
            [defaults removeObjectForKey:[NSString stringWithFormat:@"musedock.autoAvatarURL.%ld", (long)slot]];
            MDLogRelaunch([NSString stringWithFormat:@"main: cleared stale pageOpened slot=%ld (v5 migration)", (long)slot]);
        }
        [defaults setInteger:5 forKey:versionKey];
        [defaults synchronize];
        return;
    }
    if (!hasProfile) {
        // Brand-new slot: Gecko will initialize it cleanly; do not reset later
        // just because the login page has not been logged in yet.
        [defaults setInteger:5 forKey:versionKey];
        [defaults setBool:NO forKey:openedKey];
        [defaults synchronize];
        return;
    }
    BOOL opened = [defaults boolForKey:openedKey];
    BOOL loggedIn = MDSlotProfileHasHatchSession(dataRoot);
    NSInteger foreignSlot = 0;
    BOOL healthy = MDSlotProfileExtensionStateHealthy(slot, dataRoot, &foreignSlot);
    NSInteger resetVersion = [defaults integerForKey:versionKey];
    if (!loggedIn) {
        if (!healthy || !opened || resetVersion < 4) {
            // Clear the page-opened flag BEFORE relaunching/opening the tab.
            // Otherwise MDScheduleInitialURL returns early (it thinks this
            // slot already opened once), no tab touches https://muse.ai/,
            // and a freshly reset profile would again show the loading
            // overlay forever.
            [defaults setInteger:5 forKey:versionKey];
            [defaults setBool:NO forKey:openedKey];
            [defaults synchronize];
            NSString *reason = !healthy ? [NSString stringWithFormat:@"unhealthy_ext(foreign=%ld)", (long)foreignSlot]
                               : (!opened ? @"never_opened" : @"login_page_reset_v4");
            MDMoveProfileAside(slot, dataRoot, localRoot, reason);
            MDLogRelaunch([NSString stringWithFormat:@"main: cleared pageOpened slot=%ld for reset", (long)slot]);
        }
        return;
    }
    if (!healthy) {
        MDLogRelaunch([NSString stringWithFormat:@"main: slot profile damaged logged_in=1 slot=%ld foreign=%ld",
                       (long)slot, (long)foreignSlot]);
        if (!MDRestoreExtensionStateFromHealthySlot(slot, dataRoot)) {
            MDLogRelaunch([NSString stringWithFormat:@"main: extension restore failed slot=%ld", (long)slot]);
        }
    }
    if (resetVersion < 5) {
        [defaults setInteger:5 forKey:versionKey];
        [defaults synchronize];
    }
}

// Sets up the per-slot Gecko data roots and switches the symlinked AppData
// directory (tabs/history/favicons) to the same slot. Must run before Gecko
// starts and before any Reynard store opens its databases.
static void MDPrepareSlot(NSInteger slot) {
    MDStore *store = [MDStore shared];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *appSupport = store.applicationSupportPath;
    MDEnsureDirectory(appSupport);

    NSString *slotRoot = [store slotRootPath:slot];
    NSString *dataDir = [slotRoot stringByAppendingPathComponent:@"data/.mozilla/firefox"];
    NSString *localDir = [slotRoot stringByAppendingPathComponent:@"local/.mozilla/firefox"];
    NSString *slotAppData = [slotRoot stringByAppendingPathComponent:@"AppData"];
    MDRepairSlotProfile(slot);
    MDEnsureDirectory(dataDir);
    MDEnsureDirectory(localDir);
    MDEnsureDirectory(slotAppData);
    // Apply a deferred cache cleanup before Gecko opens this profile.
    [store applyPendingCacheClearForSlot:slot];

    // Per-slot Reynard AppData via a stable symlink at Application Support/AppData.
    NSString *appDataLink = [appSupport stringByAppendingPathComponent:@"AppData"];
    struct stat st;
    BOOL exists = (lstat(appDataLink.fileSystemRepresentation, &st) == 0);
    if (!exists) {
        [fm createSymbolicLinkAtPath:appDataLink withDestinationPath:slotAppData error:nil];
    } else if (S_ISLNK(st.st_mode)) {
        NSString *dest = [fm destinationOfSymbolicLinkAtPath:appDataLink error:nil];
        NSString *resolved = dest;
        if (dest.length > 0 && ![dest isAbsolutePath]) {
            resolved = [[appDataLink stringByDeletingLastPathComponent] stringByAppendingPathComponent:dest];
        }
        if (![resolved isEqualToString:slotAppData]) {
            [fm removeItemAtPath:appDataLink error:nil];
            [fm createSymbolicLinkAtPath:appDataLink withDestinationPath:slotAppData error:nil];
        }
    } else if (S_ISDIR(st.st_mode)) {
        // Legacy shared directory from an earlier build: move it into the first
        // slot that needs it, or set it aside without deleting anything.
        NSArray<NSString *> *existing = [fm contentsOfDirectoryAtPath:slotAppData error:nil];
        if (existing.count == 0) {
            [fm removeItemAtPath:slotAppData error:nil];
            if (![fm moveItemAtPath:appDataLink toPath:slotAppData error:nil]) {
                MDEnsureDirectory(slotAppData);
            }
        } else {
            NSString *legacy = [[appSupport stringByAppendingPathComponent:@"MuseDock"]
                                stringByAppendingPathComponent:[NSString stringWithFormat:@"legacy-AppData-%ld", (long)slot]];
            [fm removeItemAtPath:legacy error:nil];
            [fm moveItemAtPath:appDataLink toPath:legacy error:nil];
        }
        [fm createSymbolicLinkAtPath:appDataLink withDestinationPath:slotAppData error:nil];
    }

    setenv("MOZ_APP_DATA", dataDir.fileSystemRepresentation, 1);
    setenv("MOZ_LOCAL_APP_DATA", localDir.fileSystemRepresentation, 1);

    MDProxyPrepareForSlot(slotRoot);
    MDUsageStart(slot);
}

#pragma mark - Overlay window

@interface MDPassThroughView : UIView
@end

@implementation MDPassThroughView

- (BOOL)isOpaque {
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

@end

@interface MDOverlayWindow : UIWindow
@end

@implementation MDOverlayWindow

// UIWindow itself is a UIView: if its root view declines the hit test, the
// default implementation falls back to returning the window, swallowing every
// touch outside our small floating bar (web page input, taps, scrolls). Return
// nil so UIKit continues to the main Reynard window underneath.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

@end

#pragma mark - Account cell

@interface MDAccountCell : UITableViewCell
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIView *avatarView;
@property (nonatomic, strong) UILabel *avatarLabel;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *usageLabel;
@property (nonatomic, strong) UIView *onlineDot;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIButton *editButton;
@property (nonatomic, copy) void (^onEdit)(void);
- (void)configureWithSlot:(NSInteger)slot name:(NSString *)name note:(NSString *)note active:(BOOL)active glyph:(NSString *)glyph usageText:(NSString *)usageText usageColor:(UIColor *)usageColor online:(BOOL)online;
- (void)configureAsAddCell;
@end

@implementation MDAccountCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = MDColorHex(MD_DRAWER_BG, 1.0);
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _cardView = [[UIView alloc] init];
        _cardView.layer.cornerRadius = 14.0;
        _cardView.layer.masksToBounds = YES;
        [self.contentView addSubview:_cardView];

        _avatarView = [[UIView alloc] init];
        _avatarView.layer.cornerRadius = 11.0;
        _avatarView.layer.masksToBounds = YES;
        [_cardView addSubview:_avatarView];

        _avatarLabel = [[UILabel alloc] init];
        _avatarLabel.textAlignment = NSTextAlignmentCenter;
        _avatarLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
        [_avatarView addSubview:_avatarLabel];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        _titleLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [_cardView addSubview:_titleLabel];

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        _subtitleLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [_cardView addSubview:_subtitleLabel];

        _usageLabel = [[UILabel alloc] init];
        _usageLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _usageLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        _usageLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [_cardView addSubview:_usageLabel];

        _onlineDot = [[UIView alloc] init];
        _onlineDot.backgroundColor = MDColorHex(0x4A4F57, 1.0);
        _onlineDot.layer.cornerRadius = 5.5;
        _onlineDot.layer.borderWidth = 1.6;
        [_cardView addSubview:_onlineDot];

        _badgeLabel = [[UILabel alloc] init];
        _badgeLabel.text = @"当前";
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        _badgeLabel.textColor = MDColorHex(MD_BLUE, 1.0);
        _badgeLabel.backgroundColor = MDColorHex(MD_BLUE, 0.18);
        _badgeLabel.layer.cornerRadius = 11.0;
        _badgeLabel.layer.masksToBounds = YES;
        [_cardView addSubview:_badgeLabel];

        _editButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_editButton setImage:[UIImage systemImageNamed:@"pencil"] forState:UIControlStateNormal];
        _editButton.tintColor = MDColorHex(MD_ICON_PRIMARY, 1.0);
        [_editButton addTarget:self action:@selector(editTapped) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_editButton];
    }
    return self;
}

- (void)editTapped {
    if (self.onEdit) {
        self.onEdit();
    }
}

- (void)configureWithSlot:(NSInteger)slot name:(NSString *)name note:(NSString *)note active:(BOOL)active glyph:(NSString *)glyph usageText:(NSString *)usageText usageColor:(UIColor *)usageColor online:(BOOL)online {
    self.avatarLabel.text = glyph;
    self.titleLabel.text = name;
    self.subtitleLabel.text = note.length > 0 ? note : @"独立 Gecko 登录环境";
    self.usageLabel.text = usageText;
    self.usageLabel.textColor = usageColor;
    self.onlineDot.hidden = NO;
    self.onlineDot.backgroundColor = online ? MDColorHex(MD_GREEN, 1.0) : MDColorHex(0x4A4F57, 1.0);
    self.onlineDot.layer.borderColor = (active ? MDColorHex(MD_ROW_ACTIVE, 1.0) : MDColorHex(MD_CARD_BG, 1.0)).CGColor;

    self.cardView.backgroundColor = active ? MDColorHex(MD_ROW_ACTIVE, 1.0) : MDColorHex(MD_CARD_BG, 1.0);
    self.cardView.layer.borderWidth = active ? 0.8 : 0.0;
    self.cardView.layer.borderColor = MDColorHex(MD_BLUE, 0.55).CGColor;

    self.avatarView.backgroundColor = MDColorHex(MD_TILE_BG, 1.0);
    self.avatarView.layer.borderWidth = active ? 2.0 : 0.8;
    self.avatarView.layer.borderColor = active ? MDColorHex(MD_BLUE, 1.0).CGColor : MDColorHex(MD_LINE, 1.0).CGColor;
    self.avatarLabel.textColor = active ? MDColorHex(MD_BLUE, 1.0) : MDColorHex(MD_TEXT_PRIMARY, 1.0);
    self.badgeLabel.hidden = !active;
    self.editButton.hidden = NO;
}

- (void)configureAsAddCell {
    self.avatarLabel.text = @"+";
    self.titleLabel.text = @"新增账号";
    self.subtitleLabel.text = @"创建独立 Gecko 登录环境";
    self.usageLabel.text = [NSString stringWithFormat:@"最多 %ld 个账号", (long)kMDSlotCount];
    self.usageLabel.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
    self.onlineDot.hidden = YES;
    self.badgeLabel.hidden = YES;
    self.editButton.hidden = YES;
    self.cardView.backgroundColor = MDColorHex(0x151922, 1.0);
    self.cardView.layer.borderWidth = 0.8;
    self.cardView.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    self.avatarView.backgroundColor = MDColorHex(MD_TILE_BG, 1.0);
    self.avatarView.layer.borderWidth = 0.8;
    self.avatarView.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    self.avatarLabel.textColor = MDColorHex(MD_BLUE, 1.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    self.cardView.frame = CGRectInset(bounds, 16.0, 5.0);
    CGRect cardBounds = self.cardView.bounds;
    CGFloat h = cardBounds.size.height;

    self.avatarView.frame = CGRectMake(14.0, (h - 40.0) / 2.0, 40.0, 40.0);
    self.avatarLabel.frame = self.avatarView.bounds;
    self.onlineDot.frame = CGRectMake(CGRectGetMaxX(self.avatarView.frame) - 10.0, CGRectGetMaxY(self.avatarView.frame) - 10.0, 11.0, 11.0);
    self.editButton.frame = CGRectMake(cardBounds.size.width - 12.0 - 30.0, (h - 30.0) / 2.0, 30.0, 30.0);

    CGFloat badgeWidth = 42.0;
    CGFloat badgeX = CGRectGetMinX(self.editButton.frame) - 6.0 - badgeWidth;
    self.badgeLabel.frame = CGRectMake(badgeX, (h - 22.0) / 2.0, badgeWidth, 22.0);

    CGFloat textX = CGRectGetMaxX(self.avatarView.frame) + 12.0;
    CGFloat rightLimit = self.badgeLabel.hidden ? (CGRectGetMinX(self.editButton.frame) - 8.0) : (badgeX - 8.0);
    CGFloat textWidth = MAX(0.0, rightLimit - textX);
    self.titleLabel.frame = CGRectMake(textX, 8.0, textWidth, 22.0);
    self.subtitleLabel.frame = CGRectMake(textX, 30.0, textWidth, 17.0);
    self.usageLabel.frame = CGRectMake(textX, 48.0, textWidth, 16.0);
}

@end

#pragma mark - Account drawer

@interface MDProxySettingsViewController : UIViewController
@end

static void MDConfigureDarkNavigation(UINavigationController *nav);

@interface MDAccountDrawerController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIControl *backdrop;
@property (nonatomic, strong) UIView *panelView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIButton *proxyButton;
@property (nonatomic, strong) UILabel *sectionLabel;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *footnoteLabel;
@property (nonatomic, assign) BOOL didAnimateIn;
@property (nonatomic, assign) BOOL dismissing;
@end

@implementation MDAccountDrawerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;

    self.backdrop = [[UIControl alloc] initWithFrame:self.view.bounds];
    self.backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.0];
    self.backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.backdrop addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.backdrop];

    self.panelView = [[UIView alloc] initWithFrame:CGRectZero];
    self.panelView.backgroundColor = MDColorHex(MD_DRAWER_BG, 1.0);
    self.panelView.layer.borderWidth = 0.5;
    self.panelView.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    [self.view addSubview:self.panelView];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"Muse 多账号";
    self.titleLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightHeavy];
    self.titleLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    [self.panelView addSubview:self.titleLabel];

    self.subtitleLabel = [[UILabel alloc] init];
    self.subtitleLabel.text = @"10 个独立 Gecko 环境 · 账号互不串号";
    self.subtitleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.subtitleLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    [self.panelView addSubview:self.subtitleLabel];

    self.closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.closeButton setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    self.closeButton.tintColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    [self.closeButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [self.panelView addSubview:self.closeButton];

    self.proxyButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.proxyButton setImage:[UIImage systemImageNamed:@"globe"] forState:UIControlStateNormal];
    [self.proxyButton setTitle:@"代理" forState:UIControlStateNormal];
    self.proxyButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.proxyButton.contentEdgeInsets = UIEdgeInsetsMake(0, 8.0, 0, 8.0);
    self.proxyButton.imageEdgeInsets = UIEdgeInsetsMake(0, -2.0, 0, 2.0);
    self.proxyButton.titleEdgeInsets = UIEdgeInsetsMake(0, 2.0, 0, -2.0);
    self.proxyButton.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
    self.proxyButton.layer.cornerRadius = 9.0;
    self.proxyButton.layer.borderWidth = 0.8;
    self.proxyButton.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    [self.proxyButton setTitleColor:MDColorHex(MD_TEXT_MUTED, 1.0) forState:UIControlStateNormal];
    self.proxyButton.accessibilityLabel = @"代理设置";
    [self.proxyButton addTarget:self action:@selector(openProxySettings) forControlEvents:UIControlEventTouchUpInside];
    [self.panelView addSubview:self.proxyButton];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshProxyIndicators)
                                                 name:MDProxySettingsDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(usageChanged)
                                                 name:MDUsageDidChangeNotification
                                               object:nil];

    self.sectionLabel = [[UILabel alloc] init];
    self.sectionLabel.text = @"账号列表";
    self.sectionLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.sectionLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    [self.panelView addSubview:self.sectionLabel];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.backgroundColor = MDColorHex(MD_DRAWER_BG, 1.0);
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight = 92.0;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.showsVerticalScrollIndicator = YES;
    self.tableView.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.tableView.contentInset = UIEdgeInsetsMake(4.0, 0, 8.0, 0);
    [self.panelView addSubview:self.tableView];

    self.footnoteLabel = [[UILabel alloc] init];
    self.footnoteLabel.text = @"双指轻点刷新 · 双指右滑前进 · 双指左滑后退\n点账号切换 · 底部「新增账号」创建独立环境\n切换后应用会退出，重新打开桌面图标即生效";
    self.footnoteLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.footnoteLabel.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
    self.footnoteLabel.textAlignment = NSTextAlignmentCenter;
    self.footnoteLabel.numberOfLines = 3;
    [self.panelView addSubview:self.footnoteLabel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    self.backdrop.frame = bounds;
    CGFloat width = MIN(342.0, bounds.size.width - 44.0);
    self.panelView.frame = CGRectMake(0, 0, width, bounds.size.height);

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.view.safeAreaInsets;
    }
    self.titleLabel.frame = CGRectMake(20.0, safe.top + 18.0, width - 152.0, 32.0);
    self.subtitleLabel.frame = CGRectMake(20.0, safe.top + 52.0, width - 52.0, 18.0);
    self.closeButton.frame = CGRectMake(width - 46.0, safe.top + 14.0, 36.0, 36.0);
    self.proxyButton.frame = CGRectMake(width - 118.0, safe.top + 16.0, 62.0, 32.0);
    self.sectionLabel.frame = CGRectMake(20.0, safe.top + 88.0, width - 40.0, 18.0);

    CGFloat footnoteHeight = 48.0;
    CGFloat footnoteY = bounds.size.height - safe.bottom - 12.0 - footnoteHeight;
    self.footnoteLabel.frame = CGRectMake(16.0, footnoteY, width - 32.0, footnoteHeight);
    CGFloat tableY = safe.top + 112.0;
    self.tableView.frame = CGRectMake(0, tableY, width, MAX(0.0, footnoteY - 8.0 - tableY));
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshProxyIndicators];
}

- (void)usageChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isViewLoaded) {
            [self.tableView reloadData];
        }
    });
}

- (void)refreshProxyIndicators {
    MDProxySettings *proxy = [MDProxySettings load];
    UIColor *proxyColor = proxy.enabled ? MDColorHex(MD_BLUE, 1.0) : MDColorHex(MD_TEXT_MUTED, 1.0);
    self.proxyButton.tintColor = proxyColor;
    [self.proxyButton setTitleColor:proxyColor forState:UIControlStateNormal];
    [self.proxyButton setTitle:(proxy.enabled ? @"代理开" : @"代理") forState:UIControlStateNormal];
    NSUInteger count = [MDStore shared].slotIDs.count;
    self.subtitleLabel.text = [NSString stringWithFormat:@"%lu 个独立 Gecko 环境 · %@",
                               (unsigned long)count,
                               proxy.enabled ? @"代理已开启" : @"账号互不串号"];
    self.sectionLabel.text = [NSString stringWithFormat:@"账号列表 (%lu/%ld)",
                              (unsigned long)count, (long)kMDSlotCount];
    if (self.isViewLoaded) {
        [self.tableView reloadData];
    }
}

- (void)openProxySettings {
    if (self.presentedViewController) {
        return;
    }
    MDProxySettingsViewController *settings = [[MDProxySettingsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    MDConfigureDarkNavigation(nav);
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.didAnimateIn) {
        return;
    }
    self.didAnimateIn = YES;
    CGFloat width = self.panelView.bounds.size.width;
    self.panelView.frame = CGRectMake(-width, 0, width, self.view.bounds.size.height);
    self.backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.0];
    [UIView animateWithDuration:0.24 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.panelView.frame = CGRectMake(0, 0, width, self.view.bounds.size.height);
        self.backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    } completion:nil];
}

- (void)close {
    if (self.dismissing) {
        return;
    }
    self.dismissing = YES;
    CGFloat width = self.panelView.bounds.size.width;
    [UIView animateWithDuration:0.18 delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.panelView.frame = CGRectMake(-width, 0, width, self.view.bounds.size.height);
        self.backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.0];
    } completion:^(BOOL finished) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    MDStore *store = [MDStore shared];
    NSInteger count = (NSInteger)store.slotIDs.count;
    return count + (store.canAddSlot ? 1 : 0);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuse = @"MDAccountCell";
    MDAccountCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[MDAccountCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuse];
    }
    MDStore *store = [MDStore shared];
    NSArray<NSNumber *> *slots = [store slotIDs];
    if (indexPath.row >= (NSInteger)slots.count) {
        [cell configureAsAddCell];
        cell.onEdit = nil;
        return cell;
    }
    NSInteger slot = slots[indexPath.row].integerValue;
    NSInteger active = store.activeSlot;
    NSString *name = [store nameForSlot:slot];
    NSString *note = [store noteForSlot:slot];
    NSString *glyph = [store glyphForSlot:slot name:name];

    BOOL hasUsage = NO;
    double percent = MDUsagePercentForSlot(slot, &hasUsage);
    NSString *usageText = nil;
    UIColor *usageColor = MDColorHex(MD_TEXT_DIM, 1.0);
    if (hasUsage) {
        NSString *percentText;
        if (fabs(percent - round(percent)) < 0.05) {
            percentText = [NSString stringWithFormat:@"%.0f%%", percent];
        } else {
            percentText = [NSString stringWithFormat:@"%.1f%%", percent];
        }
        usageText = [NSString stringWithFormat:@"额度已用 %@", percentText];
        usageColor = percent >= 90.0 ? MDColorHex(0xFF6B6B, 1.0) : MDColorHex(MD_TEXT_MUTED, 1.0);
    } else {
        usageText = @"额度未获取（打开用量页后自动更新）";
    }
    BOOL online = MDUsageOnlineForSlot(slot, NULL);
    [cell configureWithSlot:slot name:name note:note active:(slot == active) glyph:glyph usageText:usageText usageColor:usageColor online:online];
    __weak typeof(self) weakSelf = self;
    cell.onEdit = ^{
        [weakSelf promptRenameForSlot:slot];
    };
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    MDStore *store = [MDStore shared];
    NSArray<NSNumber *> *slots = [store slotIDs];
    if (indexPath.row >= (NSInteger)slots.count) {
        [self promptAddAccount];
        return;
    }
    NSInteger slot = slots[indexPath.row].integerValue;
    if (slot == store.activeSlot) {
        [self close];
        return;
    }

    NSString *name = [store nameForSlot:slot];
    NSString *title = [NSString stringWithFormat:@"切换到「%@」？", name];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"切换后会自动重新打开并进入该账号。各账号的登录状态与数据互相独立。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出并切换" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [store setActiveSlot:slot];
        MDRelaunchApplication();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptAddAccount {
    MDStore *store = [MDStore shared];
    if (!store.canAddSlot) {
        return;
    }
    NSArray<NSNumber *> *slots = [store slotIDs];
    NSInteger nextSlot = 0;
    for (NSInteger candidate = 1; candidate <= kMDSlotCount; candidate++) {
        if (![slots containsObject:@(candidate)]) {
            nextSlot = candidate;
            break;
        }
    }
    if (nextSlot <= 0) {
        return;
    }
    NSString *name = [NSString stringWithFormat:@"Muse 账号 %ld", (long)nextSlot];
    NSString *message = [NSString stringWithFormat:@"将创建「%@」的独立 Gecko 环境并切换到该账号。应用会退出，重新点桌面图标打开即进入新账号。", name];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新增账号"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"新增并切换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSInteger added = [store addSlot];
        if (added <= 0) {
            return;
        }
        [store setActiveSlot:added];
        MDRelaunchApplication();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptRenameForSlot:(NSInteger)slot {
    MDStore *store = [MDStore shared];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重命名账号"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = [store nameForSlot:slot];
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UITextField *field = weakAlert.textFields.firstObject;
        NSString *name = [field.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [store setName:name forSlot:slot];
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

static void MDConfigureDarkNavigation(UINavigationController *nav) {
    if (@available(iOS 13.0, *)) {
        UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
        [appearance configureWithOpaqueBackground];
        appearance.backgroundColor = MDColorHex(MD_DRAWER_BG, 1.0);
        appearance.titleTextAttributes = @{NSForegroundColorAttributeName: MDColorHex(MD_TEXT_PRIMARY, 1.0)};
        appearance.shadowColor = MDColorHex(MD_LINE, 1.0);
        nav.navigationBar.standardAppearance = appearance;
        nav.navigationBar.scrollEdgeAppearance = appearance;
    }
    nav.navigationBar.tintColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    nav.navigationBar.barStyle = UIBarStyleBlack;
}

static NSString *MDTrimText(NSString *value) {
    if (!value) {
        return @"";
    }
    return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@interface MDProxySettingsViewController () <UITextFieldDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stackView;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISegmentedControl *typeControl;
@property (nonatomic, strong) UITextField *hostField;
@property (nonatomic, strong) UITextField *portField;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UISwitch *tlsSwitch;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *testButton;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, assign) BOOL testedOK;
@property (nonatomic, copy) NSString *testedSignature;
@end

@implementation MDProxySettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"代理设置";
    self.view.backgroundColor = MDColorHex(MD_BG, 1.0);
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(close)];
    self.testedSignature = @"";

    MDProxySettings *settings = [MDProxySettings load];

    self.enableSwitch = [[UISwitch alloc] init];
    self.enableSwitch.onTintColor = MDColorHex(MD_BLUE, 1.0);
    self.enableSwitch.on = settings.enabled;
    [self.enableSwitch addTarget:self action:@selector(formChanged) forControlEvents:UIControlEventValueChanged];

    self.typeControl = [[UISegmentedControl alloc] initWithItems:@[@"HTTP", @"SOCKS5"]];
    self.typeControl.selectedSegmentIndex = (settings.type == MDProxyTypeSOCKS5) ? 1 : 0;
    self.typeControl.backgroundColor = MDColorHex(0x0F1114, 1.0);
    self.typeControl.selectedSegmentTintColor = MDColorHex(MD_BLUE, 1.0);
    [self.typeControl setTitleTextAttributes:@{NSForegroundColorAttributeName: MDColorHex(MD_TEXT_MUTED, 1.0)} forState:UIControlStateNormal];
    [self.typeControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]} forState:UIControlStateSelected];
    [self.typeControl addTarget:self action:@selector(formChanged) forControlEvents:UIControlEventValueChanged];
    [self.typeControl.heightAnchor constraintEqualToConstant:36.0].active = YES;

    self.hostField = [self fieldWithPlaceholder:@"proxy.example.com 或 127.0.0.1" keyboard:UIKeyboardTypeURL secure:NO];
    self.hostField.text = settings.host;
    self.portField = [self fieldWithPlaceholder:@"7890" keyboard:UIKeyboardTypeNumberPad secure:NO];
    self.portField.text = settings.port > 0 ? [NSString stringWithFormat:@"%ld", (long)settings.port] : @"";
    self.userField = [self fieldWithPlaceholder:@"用户名（可选）" keyboard:UIKeyboardTypeDefault secure:NO];
    self.userField.text = settings.username;
    self.passField = [self fieldWithPlaceholder:@"密码（可选）" keyboard:UIKeyboardTypeDefault secure:YES];
    self.passField.text = settings.password;
    self.passField.textContentType = UITextContentTypePassword;

    UIToolbar *numberToolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    numberToolbar.barStyle = UIBarStyleBlack;
    numberToolbar.items = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonItemStyleDone target:self action:@selector(finishEditing)],
    ];
    [numberToolbar sizeToFit];
    self.portField.inputAccessoryView = numberToolbar;

    self.tlsSwitch = [[UISwitch alloc] init];
    self.tlsSwitch.onTintColor = MDColorHex(MD_BLUE, 1.0);
    self.tlsSwitch.on = settings.useTLS;
    [self.tlsSwitch addTarget:self action:@selector(formChanged) forControlEvents:UIControlEventValueChanged];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"填好后点「测试代理」，通过后再保存启用。";
    self.statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.statusLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    self.statusLabel.numberOfLines = 0;

    self.testButton = [self actionButtonWithTitle:@"测试代理"
                                      background:MDColorHex(MD_ROW_ACTIVE, 1.0)
                                      titleColor:MDColorHex(MD_BLUE, 1.0)];
    [self.testButton addTarget:self action:@selector(testTapped) forControlEvents:UIControlEventTouchUpInside];

    self.saveButton = [self actionButtonWithTitle:@"保存并退出应用"
                                      background:MDColorHex(MD_BLUE, 1.0)
                                      titleColor:[UIColor whiteColor]];
    [self.saveButton addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];

    UILabel *footnote = [[UILabel alloc] init];
    footnote.text = @"只对 App 内网页生效，设置页本身不走代理。密码只存本机钥匙串（不可用时回退本机存储）。HTTP 代理可选 TLS 加密连接（需代理支持，且证书受系统信任）；SOCKS5 使用远端 DNS。保存后需退出并重新打开应用生效。";
    footnote.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    footnote.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
    footnote.numberOfLines = 0;

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:self.scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    self.stackView = [[UIStackView alloc] init];
    self.stackView.axis = UILayoutConstraintAxisVertical;
    self.stackView.spacing = 12.0;
    self.stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.stackView];
    [NSLayoutConstraint activateConstraints:@[
        [self.stackView.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:16.0],
        [self.stackView.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-24.0],
        [self.stackView.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:16.0],
        [self.stackView.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-16.0],
    ]];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"全局代理";
    titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightHeavy];
    titleLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    [self.stackView addArrangedSubview:titleLabel];

    UILabel *introLabel = [[UILabel alloc] init];
    introLabel.text = @"所有账号共用这一份代理设置；每个账号的 Gecko 数据仍然互相隔离。";
    introLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    introLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    introLabel.numberOfLines = 0;
    [self.stackView addArrangedSubview:introLabel];

    [self.stackView addArrangedSubview:[self cardWithViews:@[
        [self rowWithTitle:@"启用代理" toggle:self.enableSwitch],
    ]]];

    UILabel *serverLabel = [[UILabel alloc] init];
    serverLabel.text = @"代理服务器";
    serverLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    serverLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    [self.stackView addArrangedSubview:serverLabel];

    [self.stackView addArrangedSubview:[self cardWithViews:@[
        [self rowWithTitle:@"类型" control:self.typeControl],
        [self rowWithTitle:@"主机" control:self.hostField],
        [self rowWithTitle:@"端口" control:self.portField],
        [self rowWithTitle:@"用户名" control:self.userField],
        [self rowWithTitle:@"密码" control:self.passField],
        [self rowWithTitle:@"TLS 加密" toggle:self.tlsSwitch],
    ]]];

    [self.stackView addArrangedSubview:self.statusLabel];
    [self.stackView addArrangedSubview:self.testButton];
    [self.stackView addArrangedSubview:self.saveButton];
    [self.stackView addArrangedSubview:footnote];
}

- (UITextField *)fieldWithPlaceholder:(NSString *)placeholder keyboard:(UIKeyboardType)keyboard secure:(BOOL)secure {
    UITextField *field = [[UITextField alloc] init];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    field.backgroundColor = MDColorHex(0x0F1114, 1.0);
    field.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    field.tintColor = MDColorHex(MD_BLUE, 1.0);
    field.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    field.attributedPlaceholder = [[NSAttributedString alloc] initWithString:placeholder
                                                                 attributes:@{NSForegroundColorAttributeName: MDColorHex(MD_TEXT_DIM, 1.0)}];
    field.layer.cornerRadius = 10.0;
    field.layer.borderWidth = 0.8;
    field.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    field.keyboardType = keyboard;
    field.secureTextEntry = secure;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.returnKeyType = UIReturnKeyDone;
    field.delegate = self;
    UIView *padding = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10.0, 40.0)];
    field.leftView = padding;
    field.leftViewMode = UITextFieldViewModeAlways;
    [field.heightAnchor constraintEqualToConstant:40.0].active = YES;
    [field addTarget:self action:@selector(formChanged) forControlEvents:UIControlEventEditingChanged];
    return field;
}

- (UIView *)cardWithViews:(NSArray<UIView *> *)views {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
    card.layer.cornerRadius = 14.0;
    UIStackView *inner = [[UIStackView alloc] initWithArrangedSubviews:views];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 10.0;
    inner.layoutMarginsRelativeArrangement = YES;
    inner.layoutMargins = UIEdgeInsetsMake(12.0, 14.0, 12.0, 14.0);
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
    ]];
    return card;
}

- (UILabel *)rowTitleLabel:(NSString *)title {
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    label.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}

- (UIView *)rowWithTitle:(NSString *)title control:(UIView *)control {
    UILabel *label = [self rowTitleLabel:title];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [label.widthAnchor constraintEqualToConstant:82.0].active = YES;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, control]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10.0;
    return row;
}

- (UIView *)rowWithTitle:(NSString *)title toggle:(UISwitch *)toggle {
    UILabel *label = [self rowTitleLabel:title];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, toggle]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionEqualSpacing;
    return row;
}

- (UIButton *)actionButtonWithTitle:(NSString *)title background:(UIColor *)background titleColor:(UIColor *)titleColor {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:titleColor forState:UIControlStateNormal];
    [button setTitleColor:[titleColor colorWithAlphaComponent:0.4] forState:UIControlStateDisabled];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.backgroundColor = background;
    button.layer.cornerRadius = 12.0;
    [button.heightAnchor constraintEqualToConstant:46.0].active = YES;
    return button;
}

- (MDProxySettings *)currentSettings {
    MDProxySettings *settings = [MDProxySettings load];
    settings.enabled = self.enableSwitch.isOn;
    settings.type = (self.typeControl.selectedSegmentIndex == 1) ? MDProxyTypeSOCKS5 : MDProxyTypeHTTP;
    settings.host = MDTrimText(self.hostField.text);
    settings.port = [self.portField.text integerValue];
    settings.username = MDTrimText(self.userField.text);
    settings.password = self.passField.text ?: @"";
    settings.useTLS = self.tlsSwitch.isOn;
    return settings;
}

- (NSString *)signatureForSettings:(MDProxySettings *)settings {
    return [NSString stringWithFormat:@"%ld|%@|%ld|%@|%@|%d",
            (long)settings.type,
            settings.host ?: @"",
            (long)settings.port,
            settings.username ?: @"",
            settings.password ?: @"",
            settings.useTLS ? 1 : 0];
}

- (BOOL)validateSettings:(MDProxySettings *)settings {
    if (settings.host.length == 0 || settings.port < 1 || settings.port > 65535) {
        self.statusLabel.text = @"主机或端口没填对，代理未启用。";
        self.statusLabel.textColor = MDColorHex(0xFF6B6B, 1.0);
        return NO;
    }
    return YES;
}

- (void)formChanged {
    self.testedOK = NO;
    self.testedSignature = @"";
    self.statusLabel.text = @"设置已修改，请重新「测试代理」。";
    self.statusLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
}

- (void)finishEditing {
    [self.view endEditing:YES];
}

- (void)close {
    [self.view endEditing:YES];
    if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    UIViewController *target = self.navigationController ?: self;
    [target dismissViewControllerAnimated:YES completion:nil];
}

- (void)testTapped {
    [self.view endEditing:YES];
    MDProxySettings *settings = [self currentSettings];
    if (![self validateSettings:settings]) {
        return;
    }
    self.testedOK = NO;
    self.testedSignature = @"";
    self.statusLabel.text = @"正在测试代理…";
    self.statusLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    self.testButton.enabled = NO;
    self.saveButton.enabled = NO;
    NSString *signature = [self signatureForSettings:settings];
    __weak typeof(self) weakSelf = self;
    MDProxyTest(settings, ^(BOOL ok, NSString *message, double latencyMs) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        strongSelf.testButton.enabled = YES;
        strongSelf.saveButton.enabled = YES;
        strongSelf.testedOK = ok;
        strongSelf.testedSignature = ok ? signature : @"";
        strongSelf.statusLabel.text = ok ? [NSString stringWithFormat:@"✅ %@", message]
                                         : [NSString stringWithFormat:@"❌ %@", message];
        strongSelf.statusLabel.textColor = ok ? MDColorHex(MD_GREEN, 1.0) : MDColorHex(0xFF6B6B, 1.0);
    });
}

- (void)saveTapped {
    [self.view endEditing:YES];
    MDProxySettings *settings = [self currentSettings];
    if (settings.enabled) {
        if (![self validateSettings:settings]) {
            return;
        }
        if (!self.testedOK || ![[self signatureForSettings:settings] isEqualToString:self.testedSignature]) {
            self.statusLabel.text = @"请先点「测试代理」，通过后再保存启用。";
            self.statusLabel.textColor = MDColorHex(0xFF6B6B, 1.0);
            return;
        }
    }
    [settings save];
    NSString *message = settings.enabled
        ? @"退出应用后重新打开，代理才会生效。"
        : @"退出应用后重新打开，代理才会关闭。";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"代理设置已保存"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出应用" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MDRelaunchApplication();
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end

static void MDApplyAvatarToViews(UIView *circleView, UIImageView *imageView, UILabel *label, NSInteger slot) {
    MDStore *store = [MDStore shared];
    UIColor *accent = MDColorFromHexString([store accentHexForSlot:slot], 1.0);
    circleView.backgroundColor = [accent colorWithAlphaComponent:0.82];
    UIImage *image = [store avatarImageForSlot:slot];
    if (image) {
        imageView.hidden = NO;
        imageView.image = image;
        label.hidden = YES;
    } else {
        imageView.hidden = YES;
        label.hidden = NO;
        NSString *name = [store nameForSlot:slot];
        label.text = [store glyphForSlot:slot name:name];
    }
}

#pragma mark - Edit account

@interface MDEditAccountViewController : UIViewController <UITextFieldDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate>
- (instancetype)initWithSlot:(NSInteger)slot;
@end

@interface MDEditAccountViewController ()
@property (nonatomic, assign) NSInteger slot;
@property (nonatomic, strong) UIView *avatarPreview;
@property (nonatomic, strong) UIImageView *avatarImageView;
@property (nonatomic, strong) UILabel *avatarInitialLabel;
@property (nonatomic, strong) UITextField *nameField;
@property (nonatomic, strong) UIButton *removeAvatarButton;
@property (nonatomic, strong) NSMutableArray<UIButton *> *colorButtons;
@property (nonatomic, copy) NSArray<NSString *> *colors;
@property (nonatomic, copy) NSString *selectedHex;
@property (nonatomic, strong) UIImage *pickedImage;
@property (nonatomic, assign) BOOL avatarChanged;
@property (nonatomic, assign) BOOL avatarRemoved;
@end

@implementation MDEditAccountViewController

- (instancetype)initWithSlot:(NSInteger)slot {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _slot = slot;
        _colors = @[@"3D7FFF", @"34C759", @"AF52DE", @"FF9F0A", @"FF375F",
                    @"5AC8FA", @"FFD60A", @"FF453A", @"30D158", @"64D2FF"];
        _colorButtons = [NSMutableArray array];
        _selectedHex = [[MDStore shared] accentHexForSlot:slot];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDColorHex(MD_BG, 1.0);
    self.navigationItem.title = @"编辑账号";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"取消"
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self
                                                                            action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(saveTapped)];
    self.navigationItem.rightBarButtonItem.tintColor = MDColorHex(MD_BLUE, 1.0);

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.alwaysBounceVertical = YES;
    scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:16.0],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-24.0],
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.leadingAnchor constant:18.0],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.trailingAnchor constant:-18.0],
    ]];

    UIView *avatarWrap = [[UIView alloc] init];
    avatarWrap.translatesAutoresizingMaskIntoConstraints = NO;
    [avatarWrap.heightAnchor constraintEqualToConstant:106.0].active = YES;
    [stack addArrangedSubview:avatarWrap];

    self.avatarPreview = [[UIView alloc] init];
    self.avatarPreview.translatesAutoresizingMaskIntoConstraints = NO;
    self.avatarPreview.layer.cornerRadius = 48.0;
    self.avatarPreview.layer.masksToBounds = YES;
    self.avatarPreview.layer.borderWidth = 2.5;
    [avatarWrap addSubview:self.avatarPreview];
    [NSLayoutConstraint activateConstraints:@[
        [self.avatarPreview.centerXAnchor constraintEqualToAnchor:avatarWrap.centerXAnchor],
        [self.avatarPreview.centerYAnchor constraintEqualToAnchor:avatarWrap.centerYAnchor],
        [self.avatarPreview.widthAnchor constraintEqualToConstant:96.0],
        [self.avatarPreview.heightAnchor constraintEqualToConstant:96.0],
    ]];

    self.avatarImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.avatarImageView.translatesAutoresizingMaskIntoConstraints = NO;
    self.avatarImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.avatarImageView.layer.cornerRadius = 48.0;
    self.avatarImageView.layer.masksToBounds = YES;
    [self.avatarPreview addSubview:self.avatarImageView];
    [NSLayoutConstraint activateConstraints:@[
        [self.avatarImageView.topAnchor constraintEqualToAnchor:self.avatarPreview.topAnchor],
        [self.avatarImageView.bottomAnchor constraintEqualToAnchor:self.avatarPreview.bottomAnchor],
        [self.avatarImageView.leadingAnchor constraintEqualToAnchor:self.avatarPreview.leadingAnchor],
        [self.avatarImageView.trailingAnchor constraintEqualToAnchor:self.avatarPreview.trailingAnchor],
    ]];

    self.avatarInitialLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.avatarInitialLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.avatarInitialLabel.textAlignment = NSTextAlignmentCenter;
    self.avatarInitialLabel.font = [UIFont systemFontOfSize:38 weight:UIFontWeightBold];
    self.avatarInitialLabel.textColor = [UIColor whiteColor];
    [self.avatarPreview addSubview:self.avatarInitialLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.avatarInitialLabel.centerXAnchor constraintEqualToAnchor:self.avatarPreview.centerXAnchor],
        [self.avatarInitialLabel.centerYAnchor constraintEqualToAnchor:self.avatarPreview.centerYAnchor],
    ]];

    UIButton *pickButton = [self actionButtonWithTitle:@"从相册选头像"
                                                  image:@"photo.on.rectangle"
                                             background:MDColorHex(MD_CARD_BG, 1.0)
                                              titleColor:MDColorHex(MD_TEXT_PRIMARY, 1.0)];
    [pickButton addTarget:self action:@selector(pickPhotoTapped) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:pickButton];

    self.removeAvatarButton = [self actionButtonWithTitle:@"使用默认头像"
                                                     image:nil
                                                background:MDColorHex(MD_CARD_BG, 1.0)
                                                 titleColor:MDColorHex(MD_BLUE, 1.0)];
    [self.removeAvatarButton addTarget:self action:@selector(removeAvatarTapped) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.removeAvatarButton];

    [stack addArrangedSubview:[self captionLabel:@"账号名称"]];
    UITextField *nameField = [[UITextField alloc] init];
    nameField.translatesAutoresizingMaskIntoConstraints = NO;
    nameField.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
    nameField.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
    nameField.tintColor = MDColorHex(MD_BLUE, 1.0);
    nameField.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    nameField.layer.cornerRadius = 12.0;
    nameField.layer.borderWidth = 0.8;
    nameField.layer.borderColor = MDColorHex(MD_LINE, 1.0).CGColor;
    nameField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"账号名称"
                                                                      attributes:@{NSForegroundColorAttributeName: MDColorHex(MD_TEXT_DIM, 1.0)}];
    nameField.autocorrectionType = UITextAutocorrectionTypeNo;
    nameField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    nameField.returnKeyType = UIReturnKeyDone;
    nameField.delegate = self;
    nameField.text = [[MDStore shared] nameForSlot:self.slot];
    UIView *padding = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12.0, 46.0)];
    nameField.leftView = padding;
    nameField.leftViewMode = UITextFieldViewModeAlways;
    [nameField.heightAnchor constraintEqualToConstant:46.0].active = YES;
    [nameField addTarget:self action:@selector(nameChanged) forControlEvents:UIControlEventEditingChanged];
    self.nameField = nameField;
    [stack addArrangedSubview:nameField];

    [stack addArrangedSubview:[self captionLabel:@"头像环颜色"]];
    UIScrollView *colorScroll = [[UIScrollView alloc] init];
    colorScroll.translatesAutoresizingMaskIntoConstraints = NO;
    colorScroll.showsHorizontalScrollIndicator = NO;
    colorScroll.alwaysBounceHorizontal = YES;
    [colorScroll.heightAnchor constraintEqualToConstant:44.0].active = YES;
    UIStackView *colorRow = [[UIStackView alloc] init];
    colorRow.translatesAutoresizingMaskIntoConstraints = NO;
    colorRow.axis = UILayoutConstraintAxisHorizontal;
    colorRow.alignment = UIStackViewAlignmentCenter;
    colorRow.spacing = 12.0;
    [colorScroll addSubview:colorRow];
    [NSLayoutConstraint activateConstraints:@[
        [colorRow.topAnchor constraintEqualToAnchor:colorScroll.contentLayoutGuide.topAnchor],
        [colorRow.bottomAnchor constraintEqualToAnchor:colorScroll.contentLayoutGuide.bottomAnchor],
        [colorRow.leadingAnchor constraintEqualToAnchor:colorScroll.contentLayoutGuide.leadingAnchor],
        [colorRow.trailingAnchor constraintEqualToAnchor:colorScroll.contentLayoutGuide.trailingAnchor],
        [colorRow.heightAnchor constraintEqualToAnchor:colorScroll.frameLayoutGuide.heightAnchor],
    ]];
    [self.colorButtons removeAllObjects];
    [self.colors enumerateObjectsUsingBlock:^(NSString *hex, NSUInteger idx, BOOL *stop) {
        UIButton *colorButton = [UIButton buttonWithType:UIButtonTypeCustom];
        colorButton.translatesAutoresizingMaskIntoConstraints = NO;
        colorButton.backgroundColor = MDColorFromHexString(hex, 1.0);
        colorButton.layer.cornerRadius = 17.0;
        colorButton.layer.borderColor = [UIColor whiteColor].CGColor;
        colorButton.tag = (NSInteger)idx;
        [colorButton.widthAnchor constraintEqualToConstant:34.0].active = YES;
        [colorButton.heightAnchor constraintEqualToConstant:34.0].active = YES;
        [colorButton addTarget:self action:@selector(colorTapped:) forControlEvents:UIControlEventTouchUpInside];
        [colorRow addArrangedSubview:colorButton];
        [self.colorButtons addObject:colorButton];
    }];
    [stack addArrangedSubview:colorScroll];

    if ([MDStore shared].slotIDs.count > 1) {
        UIButton *deleteButton = [self actionButtonWithTitle:@"删除账号"
                                                       image:@"trash"
                                                  background:MDColorHex(MD_CARD_BG, 1.0)
                                                   titleColor:MDColorHex(0xFF453A, 1.0)];
        [deleteButton addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:deleteButton];
        UILabel *deleteNote = [[UILabel alloc] init];
        deleteNote.text = @"删除会清除该账号的独立登录数据（Cookie / 缓存 / 标签页），无法恢复。";
        deleteNote.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
        deleteNote.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
        deleteNote.numberOfLines = 0;
        [stack addArrangedSubview:deleteNote];
    }

    UILabel *footnote = [[UILabel alloc] init];
    footnote.text = @"头像、名称和颜色只保存在本机；每个账号仍使用独立的 Gecko 环境。";
    footnote.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    footnote.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
    footnote.numberOfLines = 0;
    [stack addArrangedSubview:footnote];

    [self updateAvatarPreview];
}

- (UILabel *)captionLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    label.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    return label;
}

- (UIButton *)actionButtonWithTitle:(NSString *)title image:(NSString *)imageName background:(UIColor *)background titleColor:(UIColor *)titleColor {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:titleColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.backgroundColor = background;
    button.layer.cornerRadius = 12.0;
    if (imageName.length > 0) {
        [button setImage:[UIImage systemImageNamed:imageName] forState:UIControlStateNormal];
        button.tintColor = titleColor;
        button.imageEdgeInsets = UIEdgeInsetsMake(0, -4.0, 0, 4.0);
        button.titleEdgeInsets = UIEdgeInsetsMake(0, 4.0, 0, -4.0);
    }
    [button.heightAnchor constraintEqualToConstant:46.0].active = YES;
    return button;
}

- (UIImage *)currentAvatarImage {
    if (self.avatarChanged) {
        return self.avatarRemoved ? nil : self.pickedImage;
    }
    return [[MDStore shared] avatarImageForSlot:self.slot];
}

- (void)updateAvatarPreview {
    UIColor *accent = MDColorFromHexString(self.selectedHex, 1.0);
    self.avatarPreview.backgroundColor = [accent colorWithAlphaComponent:0.86];
    self.avatarPreview.layer.borderColor = accent.CGColor;
    UIImage *image = [self currentAvatarImage];
    if (image) {
        self.avatarImageView.image = image;
        self.avatarImageView.hidden = NO;
        self.avatarInitialLabel.hidden = YES;
    } else {
        self.avatarImageView.hidden = YES;
        self.avatarInitialLabel.hidden = NO;
        NSString *name = self.nameField.text;
        if (name.length == 0) {
            name = [[MDStore shared] nameForSlot:self.slot];
        }
        self.avatarInitialLabel.text = [[MDStore shared] glyphForSlot:self.slot name:name];
    }
    self.removeAvatarButton.hidden = (image == nil);
    [self.colors enumerateObjectsUsingBlock:^(NSString *hex, NSUInteger idx, BOOL *stop) {
        if (idx < self.colorButtons.count) {
            UIButton *button = self.colorButtons[idx];
            BOOL selected = [hex isEqualToString:self.selectedHex];
            button.layer.borderWidth = selected ? 2.5 : 0.0;
            button.alpha = selected ? 1.0 : 0.80;
        }
    }];
}

- (void)nameChanged {
    [self updateAvatarPreview];
}

- (void)colorTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.colors.count) {
        return;
    }
    self.selectedHex = self.colors[sender.tag];
    [self updateAvatarPreview];
}

- (void)pickPhotoTapped {
    [self.view endEditing:YES];
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) {
        return;
    }
    UIImagePickerController *picker = [[UIImagePickerController alloc] init];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.allowsEditing = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)removeAvatarTapped {
    self.avatarChanged = YES;
    self.avatarRemoved = YES;
    self.pickedImage = nil;
    [self updateAvatarPreview];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *image = info[UIImagePickerControllerEditedImage] ?: info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:^{
        if (image) {
            self.pickedImage = image;
            self.avatarChanged = YES;
            self.avatarRemoved = NO;
            [self updateAvatarPreview];
        }
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)cancelTapped {
    [self.view endEditing:YES];
    [self closeSelf];
}

- (void)saveTapped {
    [self.view endEditing:YES];
    MDStore *store = [MDStore shared];
    NSString *name = [self.nameField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (name.length == 0) {
        name = [NSString stringWithFormat:@"Muse 账号 %ld", (long)self.slot];
    }
    [store setName:name forSlot:self.slot];
    [store setAccentHex:self.selectedHex forSlot:self.slot];
    if (self.avatarChanged) {
        [store saveAvatarImage:(self.avatarRemoved ? nil : self.pickedImage) forSlot:self.slot];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:MDStoreDidChangeNotification object:nil];
    [self closeSelf];
}

- (void)deleteTapped {
    MDStore *store = [MDStore shared];
    if (store.slotIDs.count <= 1) {
        return;
    }
    NSString *name = [store nameForSlot:self.slot];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除账号？"
                                                                   message:[NSString stringWithFormat:@"将删除「%@」及该账号的独立登录数据（Cookie / 缓存 / 标签页），无法恢复。", name]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        MDStore *s = [MDStore shared];
        if (s.slotIDs.count <= 1) {
            return;
        }
        BOOL wasActive = ([s activeSlot] == weakSelf.slot);
        [s removeSlot:weakSelf.slot];
        [[NSNotificationCenter defaultCenter] postNotificationName:MDStoreDidChangeNotification object:nil];
        if (wasActive) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MDRelaunchApplication();
            });
        } else {
            [weakSelf closeSelf];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)closeSelf {
    if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:^{
            MDEnsureMainReynardWindowIsKey();
        }];
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end

#pragma mark - Settings account cell

@interface MDSettingsAccountCell : UITableViewCell
@property (nonatomic, strong) UIView *circleView;
@property (nonatomic, strong) UIImageView *avatarImageView;
@property (nonatomic, strong) UILabel *avatarLabel;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *detailLabel;
- (void)configureWithSlot:(NSInteger)slot;
@end

@implementation MDSettingsAccountCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        UIView *selected = [[UIView alloc] init];
        selected.backgroundColor = MDColorHex(MD_ROW_ACTIVE, 1.0);
        self.selectedBackgroundView = selected;

        self.circleView = [[UIView alloc] init];
        self.circleView.layer.cornerRadius = 19.0;
        self.circleView.layer.masksToBounds = YES;
        [self.contentView addSubview:self.circleView];

        self.avatarImageView = [[UIImageView alloc] init];
        self.avatarImageView.contentMode = UIViewContentModeScaleAspectFill;
        self.avatarImageView.layer.cornerRadius = 19.0;
        self.avatarImageView.layer.masksToBounds = YES;
        [self.circleView addSubview:self.avatarImageView];

        self.avatarLabel = [[UILabel alloc] init];
        self.avatarLabel.textAlignment = NSTextAlignmentCenter;
        self.avatarLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        self.avatarLabel.textColor = [UIColor whiteColor];
        [self.circleView addSubview:self.avatarLabel];

        self.nameLabel = [[UILabel alloc] init];
        self.nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        self.nameLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
        self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:self.nameLabel];

        self.detailLabel = [[UILabel alloc] init];
        self.detailLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
        self.detailLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        self.detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:self.detailLabel];
    }
    return self;
}

- (void)configureWithSlot:(NSInteger)slot {
    MDApplyAvatarToViews(self.circleView, self.avatarImageView, self.avatarLabel, slot);
    MDStore *store = [MDStore shared];
    self.nameLabel.text = [store nameForSlot:slot];
    BOOL active = ([store activeSlot] == slot);
    BOOL hasUsage = NO;
    double percent = MDUsagePercentForSlot(slot, &hasUsage);
    BOOL hasOnline = NO;
    BOOL online = MDUsageOnlineForSlot(slot, &hasOnline);
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (active) {
        [parts addObject:@"当前账号"];
    }
    if (hasUsage) {
        [parts addObject:[NSString stringWithFormat:@"额度已用 %.0f%%", percent]];
    } else {
        [parts addObject:@"额度未获取"];
    }
    if (hasOnline) {
        [parts addObject:(online ? @"在线" : @"离线")];
    }
    self.detailLabel.text = [parts componentsJoinedByString:@" · "];
    self.detailLabel.textColor = (hasUsage && percent >= 90.0) ? MDColorHex(0xFF453A, 1.0) : MDColorHex(MD_TEXT_MUTED, 1.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    self.circleView.frame = CGRectMake(16.0, (bounds.size.height - 38.0) / 2.0, 38.0, 38.0);
    self.avatarImageView.frame = self.circleView.bounds;
    self.avatarLabel.frame = self.circleView.bounds;
    CGFloat textX = 66.0;
    CGFloat textWidth = MAX(0.0, bounds.size.width - textX - 36.0);
    self.nameLabel.frame = CGRectMake(textX, 9.0, textWidth, 21.0);
    self.detailLabel.frame = CGRectMake(textX, 31.0, textWidth, 17.0);
}

@end

#pragma mark - Settings

@interface MDSettingsViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end

@interface MDSettingsViewController ()
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, copy) NSString *cacheSizeText;
@property (nonatomic, assign) BOOL loadingCacheSize;
@end

@implementation MDSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = MDColorHex(MD_BG, 1.0);
    self.navigationItem.title = @"设置";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(doneTapped)];
    self.navigationItem.rightBarButtonItem.tintColor = MDColorHex(MD_BLUE, 1.0);
    self.cacheSizeText = @"计算中…";

    UITableView *tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tableView.backgroundColor = MDColorHex(MD_BG, 1.0);
    tableView.separatorColor = MDColorHex(MD_LINE, 1.0);
    tableView.dataSource = self;
    tableView.delegate = self;
    tableView.rowHeight = 58.0;
    self.tableView = tableView;
    [self.view addSubview:tableView];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(reloadSettings) name:MDStoreDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(reloadSettings) name:MDProxySettingsDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(reloadSettings) name:MDUsageDidChangeNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
    [self refreshCacheSize];
}

- (void)refreshCacheSize {
    if (self.loadingCacheSize) {
        return;
    }
    self.loadingCacheSize = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        unsigned long long bytes = [[MDStore shared] totalCacheBytes];
        NSString *text = nil;
        if (bytes >= 1024ULL * 1024ULL) {
            text = [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
        } else {
            text = [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.loadingCacheSize = NO;
            weakSelf.cacheSizeText = text;
            if (weakSelf.isViewLoaded) {
                [weakSelf refreshVisibleCacheCell];
            }
        });
    });
}

- (void)refreshVisibleAccountCells {
    MDStore *store = [MDStore shared];
    NSArray<NSNumber *> *slots = [store slotIDs];
    for (NSIndexPath *ip in self.tableView.indexPathsForVisibleRows) {
        if (ip.section != 1 || ip.row >= (NSInteger)slots.count) {
            continue;
        }
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:ip];
        if ([cell isKindOfClass:[MDSettingsAccountCell class]]) {
            [(MDSettingsAccountCell *)cell configureWithSlot:slots[ip.row].integerValue];
        }
    }
}

- (void)refreshVisibleCacheCell {
    for (NSIndexPath *ip in self.tableView.indexPathsForVisibleRows) {
        if (ip.section != 3 || ip.row != 0) {
            continue;
        }
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:ip];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"当前约 %@ · 退出后清理，保留登录态", self.cacheSizeText ?: @"计算中…"];
    }
}

- (void)refreshVisibleProxyCell {
    for (NSIndexPath *ip in self.tableView.indexPathsForVisibleRows) {
        if (ip.section != 2 || ip.row != 0) {
            continue;
        }
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:ip];
        MDProxySettings *proxy = [MDProxySettings load];
        if (proxy.enabled && [proxy isValid]) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@:%ld · 已开启",
                                         proxy.type == MDProxyTypeSOCKS5 ? @"SOCKS5" : @"HTTP",
                                         proxy.host ?: @"", (long)proxy.port];
            cell.detailTextLabel.textColor = MDColorHex(MD_BLUE, 1.0);
        } else if (proxy.enabled) {
            cell.detailTextLabel.text = @"配置不完整，代理未启用";
            cell.detailTextLabel.textColor = MDColorHex(0xFF453A, 1.0);
        } else {
            cell.detailTextLabel.text = @"未开启 · 支持 HTTP / SOCKS5、账号密码与 TLS";
            cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        }
    }
}

- (void)reloadSettingsPreservingScroll {
    if (!self.isViewLoaded || !self.tableView) {
        return;
    }
    CGPoint offset = self.tableView.contentOffset;
    [self.tableView reloadData];
    [self.tableView layoutIfNeeded];
    __weak typeof(self) weakSelf = self;
    // UITableView may recompute contentSize on the next layout pass; restore
    // after that pass so usage/cache notifications never yank the user to the
    // top while reading the bottom of Settings.
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isViewLoaded || !strongSelf.tableView) {
            return;
        }
        [strongSelf.tableView layoutIfNeeded];
        CGPoint target = offset;
        CGFloat minY = -strongSelf.tableView.adjustedContentInset.top;
        CGFloat maxY = MAX(minY, strongSelf.tableView.contentSize.height - strongSelf.tableView.bounds.size.height + strongSelf.tableView.adjustedContentInset.bottom);
        if (target.y > maxY) target.y = maxY;
        if (target.y < minY) target.y = minY;
        [strongSelf.tableView setContentOffset:target animated:NO];
    });
}

- (void)reloadSettings {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isViewLoaded || !self.tableView) {
            return;
        }
        // Periodic quota/cache/proxy updates must NOT call reloadData: it can
        // reset the scroll position while the user is at the bottom. Only
        // refresh cells in place, unless the account row count actually changed.
        MDStore *store = [MDStore shared];
        NSInteger expectedRows = (NSInteger)store.slotIDs.count + (store.canAddSlot ? 1 : 0);
        if (self.tableView.numberOfSections == 5 &&
            [self.tableView numberOfRowsInSection:1] == expectedRows) {
            [self refreshVisibleAccountCells];
            [self refreshVisibleCacheCell];
            [self refreshVisibleProxyCell];
            return;
        }
        [self reloadSettingsPreservingScroll];
    });
}

- (void)doneTapped {
    __weak typeof(self) weakSelf = self;
    [self dismissViewControllerAnimated:YES completion:^{
        MDEnsureMainReynardWindowIsKey();
        (void)weakSelf;
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 1) {
        MDStore *store = [MDStore shared];
        return (NSInteger)store.slotIDs.count + (store.canAddSlot ? 1 : 0);
    }
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"外观";
        case 1: return @"账号";
        case 2: return @"代理";
        case 3: return @"缓存";
        default: return @"诊断";
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0:
            return @"选择 App 内网页的浅色 / 深色外观，切换到前台后自动生效。";
        case 1:
            return @"每个账号使用独立的 Gecko 数据目录，登录态与 Cookie 互不相通；点账号可编辑头像、名称和颜色，左滑可清缓存或删除。";
        case 2:
            return @"代理只对 App 内网页生效，保存后需退出并重新打开应用才会生效。";
        case 3:
            return @"只清网页缓存，保留登录态和聊天数据。大小为近似统计。当前账号的清理会在重新打开应用时执行。";
        default:
            return @"切换 / 新增账号后若停在桌面没有自动回来，可点开查看拉起诊断日志。";
    }
}

- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        UITableViewHeaderFooterView *footer = (UITableViewHeaderFooterView *)view;
        footer.textLabel.textColor = MDColorHex(MD_TEXT_DIM, 1.0);
        footer.textLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) {
        NSInteger count = (NSInteger)[MDStore shared].slotIDs.count;
        if (indexPath.row < count) {
            return 60.0;
        }
    }
    return 58.0;
}

- (void)appearanceChanged:(UISegmentedControl *)sender {
    NSArray<NSString *> *modes = @[@"system", @"light", @"dark"];
    if (sender.selectedSegmentIndex < 0 || sender.selectedSegmentIndex >= (NSInteger)modes.count) {
        return;
    }
    [[MDStore shared] setAppearanceMode:modes[sender.selectedSegmentIndex]];
    MDApplyStoredAppearance();
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    MDStore *store = [MDStore shared];
    if (indexPath.section == 0) {
        static NSString * const appearanceReuse = @"MDAppearanceRow";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:appearanceReuse];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:appearanceReuse];
            cell.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISegmentedControl *segmented = [[UISegmentedControl alloc] initWithItems:@[@"跟随系统", @"浅色", @"深色"]];
            segmented.frame = CGRectMake(0, 0, 186.0, 32.0);
            segmented.selectedSegmentTintColor = MDColorHex(MD_BLUE, 1.0);
            [segmented setTitleTextAttributes:@{NSForegroundColorAttributeName: MDColorHex(MD_TEXT_MUTED, 1.0)} forState:UIControlStateNormal];
            [segmented setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]} forState:UIControlStateSelected];
            [segmented addTarget:self action:@selector(appearanceChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = segmented;
        }
        cell.textLabel.text = @"外观模式";
        UISegmentedControl *segmented = (UISegmentedControl *)cell.accessoryView;
        NSString *mode = [store appearanceMode];
        segmented.selectedSegmentIndex = [mode isEqualToString:@"light"] ? 1 : ([mode isEqualToString:@"dark"] ? 2 : 0);
        return cell;
    }

    if (indexPath.section == 2) {
        static NSString * const proxyReuse = @"MDProxyRow";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:proxyReuse];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:proxyReuse];
            cell.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
            cell.detailTextLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
            cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
            cell.tintColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        }
        cell.textLabel.text = @"代理配置";
        MDProxySettings *proxy = [MDProxySettings load];
        NSString *detail = nil;
        if (proxy.enabled && [proxy isValid]) {
            detail = [NSString stringWithFormat:@"%@ · %@:%ld · 已开启",
                      proxy.type == MDProxyTypeSOCKS5 ? @"SOCKS5" : @"HTTP",
                      proxy.host ?: @"",
                      (long)proxy.port];
            cell.detailTextLabel.textColor = MDColorHex(MD_BLUE, 1.0);
        } else if (proxy.enabled) {
            detail = @"配置不完整，代理未启用";
            cell.detailTextLabel.textColor = MDColorHex(0xFF453A, 1.0);
        } else {
            detail = @"未开启 · 支持 HTTP / SOCKS5、账号密码与 TLS";
            cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        }
        cell.detailTextLabel.text = detail;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == 4) {
        static NSString * const diagReuse = @"MDDiagRow";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:diagReuse];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:diagReuse];
            cell.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = MDColorHex(MD_TEXT_PRIMARY, 1.0);
            cell.detailTextLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
            cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        cell.textLabel.text = @"诊断日志（重开/额度）";
        cell.detailTextLabel.text = @"查看上次切换 / 新增账号后的拉起记录";
        return cell;
    }

    if (indexPath.section == 3) {
        static NSString * const cacheReuse = @"MDCacheRow";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cacheReuse];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cacheReuse];
            cell.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
            cell.textLabel.textColor = MDColorHex(MD_BLUE, 1.0);
            cell.detailTextLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
            cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
            cell.accessoryType = UITableViewCellAccessoryNone;
        }
        cell.textLabel.text = @"清理全部缓存";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"当前约 %@ · 退出后清理，保留登录态", self.cacheSizeText ?: @"计算中…"];
        return cell;
    }

    NSArray<NSNumber *> *slots = [store slotIDs];
    if (indexPath.row < (NSInteger)slots.count) {
        static NSString * const accountReuse = @"MDSettingsAccountCell";
        MDSettingsAccountCell *cell = [tableView dequeueReusableCellWithIdentifier:accountReuse];
        if (!cell) {
            cell = [[MDSettingsAccountCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:accountReuse];
        }
        [cell configureWithSlot:slots[indexPath.row].integerValue];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.tintColor = MDColorHex(MD_TEXT_MUTED, 1.0);
        return cell;
    }

    static NSString * const addReuse = @"MDAddAccountRow";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:addReuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:addReuse];
        cell.backgroundColor = MDColorHex(MD_CARD_BG, 1.0);
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        cell.textLabel.textColor = MDColorHex(MD_BLUE, 1.0);
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
        cell.detailTextLabel.textColor = MDColorHex(MD_TEXT_MUTED, 1.0);
    }
    cell.textLabel.text = @"＋ 新增账号";
    cell.detailTextLabel.text = @"创建独立的 Gecko 登录环境";
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        return;
    }
    if (indexPath.section == 2) {
        MDProxySettingsViewController *proxy = [[MDProxySettingsViewController alloc] init];
        [self.navigationController pushViewController:proxy animated:YES];
        return;
    }
    if (indexPath.section == 3) {
        [self confirmClearAllCaches];
        return;
    }
    if (indexPath.section == 4) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"诊断日志（重开/额度）"
                                                                       message:MDReadRelaunchLog()
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSArray<NSNumber *> *slots = [[MDStore shared] slotIDs];
    if (indexPath.row < (NSInteger)slots.count) {
        MDEditAccountViewController *edit = [[MDEditAccountViewController alloc] initWithSlot:slots[indexPath.row].integerValue];
        [self.navigationController pushViewController:edit animated:YES];
        return;
    }
    [self promptAddAccount];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1) {
        return nil;
    }
    MDStore *store = [MDStore shared];
    NSArray<NSNumber *> *slots = [store slotIDs];
    if (indexPath.row >= (NSInteger)slots.count || slots.count <= 1) {
        return nil;
    }
    NSInteger slot = slots[indexPath.row].integerValue;
    UIContextualAction *deleteAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                               title:@"删除"
                                                                             handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        completionHandler(YES);
        [self confirmDeleteSlot:slot];
    }];
    UIContextualAction *cacheAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                              title:@"清缓存"
                                                                            handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        completionHandler(YES);
        [self clearCacheForSlot:slot];
    }];
    cacheAction.backgroundColor = MDColorHex(0x3A3F4A, 1.0);
    return [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, cacheAction]];
}

- (void)clearCacheForSlot:(NSInteger)slot {
    MDStore *store = [MDStore shared];
    NSString *name = [store nameForSlot:slot];
    if (slot == [store activeSlot]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清理当前账号缓存"
                                                                       message:@"当前账号正在运行，需要退出应用；重新打开后会自动清理网页缓存（保留登录态和聊天数据）。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"退出并清理" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            [store clearCacheForSlot:slot];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MDRelaunchApplication();
            });
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [store clearCacheForSlot:slot];
    [self refreshCacheSize];
    UIAlertController *done = [UIAlertController alertControllerWithTitle:@"缓存已清理"
                                                                  message:[NSString stringWithFormat:@"已清理「%@」的网页缓存，登录态保持不变。", name]
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [done addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:done animated:YES completion:nil];
}

- (void)confirmClearAllCaches {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清理全部缓存"
                                                                   message:@"将清理所有账号的网页缓存（保留登录态和聊天数据）。当前账号会在退出后重新打开时清理，应用随后退出。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"清理并退出" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [[MDStore shared] scheduleClearAllCaches];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MDRelaunchApplication();
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDeleteSlot:(NSInteger)slot {
    MDStore *store = [MDStore shared];
    if (store.slotIDs.count <= 1) {
        return;
    }
    NSString *name = [store nameForSlot:slot];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"删除账号？"
                                                                   message:[NSString stringWithFormat:@"将删除「%@」及该账号的独立登录数据（Cookie / 缓存 / 标签页），无法恢复。", name]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        MDStore *s = [MDStore shared];
        if (s.slotIDs.count <= 1) {
            return;
        }
        BOOL wasActive = ([s activeSlot] == slot);
        [s removeSlot:slot];
        if (wasActive) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MDRelaunchApplication();
            });
        } else if (weakSelf.isViewLoaded) {
            [weakSelf.tableView reloadData];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptAddAccount {
    MDStore *store = [MDStore shared];
    if (!store.canAddSlot) {
        return;
    }
    NSArray<NSNumber *> *slots = [store slotIDs];
    NSInteger nextSlot = 0;
    for (NSInteger candidate = 1; candidate <= kMDSlotCount; candidate++) {
        if (![slots containsObject:@(candidate)]) {
            nextSlot = candidate;
            break;
        }
    }
    if (nextSlot <= 0) {
        return;
    }
    NSString *name = [NSString stringWithFormat:@"Muse 账号 %ld", (long)nextSlot];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新增账号"
                                                                   message:[NSString stringWithFormat:@"将创建「%@」的独立 Gecko 环境并切换到该账号。应用会退出，重新点桌面图标打开即进入新账号。", name]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"新增并切换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSInteger added = [store addSlot];
        if (added <= 0) {
            return;
        }
        [store setActiveSlot:added];
        MDRelaunchApplication();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Root overlay

static void MDScheduleInitialURL(void);

@interface MDRootController : UIViewController
@property (nonatomic, strong) MDPassThroughView *barEffect;
@property (nonatomic, strong) UIView *barCluster;
@property (nonatomic, strong) UIScrollView *barScrollView;
@property (nonatomic, strong) NSArray<UIView *> *barItems;
@property (nonatomic, strong) NSArray<UIButton *> *barNavButtons;
@property (nonatomic, strong) UIButton *floatingBall;
@property (nonatomic, strong) UIControl *dismissCatcher;
@property (nonatomic, assign) BOOL barExpanded;
@property (nonatomic, assign) CGPoint ballPanStartCenter;
@property (nonatomic, strong) UIView *loadingOverlay;
@property (nonatomic, strong) UIActivityIndicatorView *loadingSpinner;
@property (nonatomic, strong) UILabel *loadingTitleLabel;
@property (nonatomic, strong) UILabel *loadingSubtitleLabel;
@property (nonatomic, strong) UIButton *loadingRetryButton;
@property (nonatomic, assign) BOOL longLoadAlertShown;
@property (nonatomic, strong) NSTimer *loadingTimer;
@property (nonatomic, assign) BOOL loadingFinished;
@property (nonatomic, strong) NSTimer *keyGuardTimer;
@end

static BOOL gMDBootstrapURLLaunched = NO;
static CFAbsoluteTime gMDBootstrapBaseline = 0;

@implementation MDRootController

- (void)presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)flag completion:(void (^)(void))completion {
    UIWindow *window = self.view.window;
    if (window && !window.isKeyWindow) {
        [window makeKeyWindow];
    }
    [super presentViewController:viewControllerToPresent animated:flag completion:completion];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view = [[MDPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    self.barEffect = [[MDPassThroughView alloc] initWithFrame:CGRectZero];
    self.barEffect.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.barEffect];

    self.barCluster = [[UIView alloc] initWithFrame:CGRectZero];
    self.barCluster.backgroundColor = MDAdaptiveColor(0xF8F8FA, 0x1E1E20);
    self.barCluster.alpha = 0.95;
    self.barCluster.layer.cornerRadius = 25.0;
    self.barCluster.layer.masksToBounds = YES;
    self.barCluster.layer.borderWidth = 0.8;
    self.barCluster.layer.borderColor = MDAdaptiveColor(0xE2E3E7, 0x3A3A3C).CGColor;
    self.barCluster.hidden = YES;
    [self.barEffect addSubview:self.barCluster];

    self.barScrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    self.barScrollView.backgroundColor = [UIColor clearColor];
    self.barScrollView.showsHorizontalScrollIndicator = NO;
    self.barScrollView.showsVerticalScrollIndicator = NO;
    self.barScrollView.alwaysBounceHorizontal = NO;
    self.barScrollView.alwaysBounceVertical = NO;
    [self.barCluster addSubview:self.barScrollView];

    self.floatingBall = [UIButton buttonWithType:UIButtonTypeCustom];
    self.floatingBall.backgroundColor = MDAdaptiveColor(0xFFFFFF, 0x1C1C1E);
    self.floatingBall.layer.cornerRadius = 18.0;
    self.floatingBall.layer.borderWidth = 0.8;
    self.floatingBall.layer.borderColor = MDAdaptiveColor(0xE2E3E7, 0x3A3A3C).CGColor;
    self.floatingBall.layer.shadowColor = [UIColor blackColor].CGColor;
    self.floatingBall.layer.shadowOpacity = 0.18;
    self.floatingBall.layer.shadowRadius = 4.0;
    self.floatingBall.layer.shadowOffset = CGSizeMake(0, 1.5);
    self.floatingBall.layer.masksToBounds = NO;
    [self.floatingBall addTarget:self action:@selector(toggleBarExpanded) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *ballPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(ballPanned:)];
    ballPan.minimumNumberOfTouches = 1;
    ballPan.maximumNumberOfTouches = 1;
    [self.floatingBall addGestureRecognizer:ballPan];
    [self.barEffect addSubview:self.floatingBall];
    [self setupNavButtons];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(barNeedsRefresh) name:MDStoreDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(barNeedsRefresh) name:MDUsageDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(barNeedsRefresh) name:MDProxySettingsDidChangeNotification object:nil];

    [self refreshBar];
    [self setupLoadingOverlay];
    [self beginLoadingOverlay];

    __weak typeof(self) weakKeySelf = self;
    self.keyGuardTimer = [NSTimer timerWithTimeInterval:0.5
                                                 repeats:YES
                                                   block:^(NSTimer *timer) {
        __strong typeof(weakKeySelf) strongSelf = weakKeySelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        MDEnsureMainReynardWindowIsKey();
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.keyGuardTimer forMode:NSRunLoopCommonModes];
    MDEnsureMainReynardWindowIsKey();
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    MDEnsureMainReynardWindowIsKey();
}

- (void)dealloc {
    [_loadingTimer invalidate];
    [_keyGuardTimer invalidate];
}

- (void)setupLoadingOverlay {
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = MDAdaptiveColor(0xFFFFFF, MD_BG);
    overlay.hidden = YES;
    overlay.alpha = 0.0;
    [self.view insertSubview:overlay belowSubview:self.barEffect];
    self.loadingOverlay = overlay;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12.0;
    [overlay addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:overlay.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:overlay.centerYAnchor constant:-36.0],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:overlay.leadingAnchor constant:28.0],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:overlay.trailingAnchor constant:-28.0],
    ]];

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.color = MDAdaptiveColor(0x111111, MD_TEXT_PRIMARY);
    spinner.hidesWhenStopped = NO;
    spinner.transform = CGAffineTransformMakeScale(1.15, 1.15);
    [spinner startAnimating];
    self.loadingSpinner = spinner;
    [stack addArrangedSubview:spinner];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"正在加载 Muse";
    title.font = [UIFont systemFontOfSize:19 weight:UIFontWeightSemibold];
    title.textColor = MDAdaptiveColor(0x111111, MD_TEXT_PRIMARY);
    title.textAlignment = NSTextAlignmentCenter;
    self.loadingTitleLabel = title;
    [stack addArrangedSubview:title];

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.text = @"正在打开 muse.ai · 未登录将进入登录页\n首次进入账号可能需要几秒钟";
    subtitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    subtitle.textColor = MDAdaptiveColor(0x6B7280, MD_TEXT_MUTED);
    subtitle.textAlignment = NSTextAlignmentCenter;
    subtitle.numberOfLines = 0;
    self.loadingSubtitleLabel = subtitle;
    [stack addArrangedSubview:subtitle];

    UIButton *retry = [UIButton buttonWithType:UIButtonTypeCustom];
    [retry setTitle:@"重新加载" forState:UIControlStateNormal];
    [retry setTitleColor:MDAdaptiveColor(0x007AFF, 0x4DA3FF) forState:UIControlStateNormal];
    retry.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    retry.backgroundColor = MDAdaptiveColor(0xF2F3F5, MD_CARD_BG);
    retry.layer.cornerRadius = 10.0;
    retry.layer.borderWidth = 0.8;
    retry.layer.borderColor = MDAdaptiveColor(0xE2E3E7, MD_LINE).CGColor;
    retry.contentEdgeInsets = UIEdgeInsetsMake(8.0, 16.0, 8.0, 16.0);
    retry.hidden = YES;
    [retry addTarget:self action:@selector(loadingRetryTapped) forControlEvents:UIControlEventTouchUpInside];
    self.loadingRetryButton = retry;
    [stack addArrangedSubview:retry];
}

- (void)beginLoadingOverlay {
    self.loadingFinished = NO;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.loadingFinished) {
            return;
        }
        if (MDLastPageHeartbeatTime() > gMDProcessStartTime) {
            [strongSelf finishLoadingOverlay];
            return;
        }
        strongSelf.loadingOverlay.hidden = NO;
        [UIView animateWithDuration:0.12 animations:^{
            strongSelf.loadingOverlay.alpha = 1.0;
        }];
    });
    [self.loadingTimer invalidate];
    if (!self.loadingTimer) {
        self.loadingTimer = [NSTimer timerWithTimeInterval:0.04
                                                   repeats:YES
                                                     block:^(NSTimer *timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                [timer invalidate];
                return;
            }
            [strongSelf checkLoadingState];
        }];
        [[NSRunLoop mainRunLoop] addTimer:self.loadingTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)checkLoadingState {
    if (self.loadingFinished) {
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (MDLastPageHeartbeatTime() > gMDProcessStartTime) {
        [self finishLoadingOverlay];
        return;
    }
    CFAbsoluteTime elapsed = now - gMDProcessStartTime;
    if (elapsed > 9.0 && self.loadingRetryButton.hidden) {
        self.loadingRetryButton.hidden = NO;
        self.loadingSubtitleLabel.text = @"加载时间较长：可检查网络 / 代理设置，\n或点右上角悬浮球展开后切换账号。";
    }
    if (elapsed > 45.0) {
        self.loadingSubtitleLabel.text = @"页面响应较慢，可点右上角悬浮球展开后检查代理或切换账号。";
    }
    if (elapsed > 12.0 && !self.longLoadAlertShown && !self.presentedViewController) {
        self.longLoadAlertShown = YES;
        __weak typeof(self) weakSelf = self;
        UIAlertController *tip = [UIAlertController alertControllerWithTitle:@"加载时间较长"
                                                                     message:@"如果手机开着全局代理/VPN，同时 MuseDock 也开了内置代理，两层代理可能冲突：已登录账号有本地缓存还能打开，新账号首次登录会一直加载。请只保留一层代理后再试。"
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [tip addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        [tip addAction:[UIAlertAction actionWithTitle:@"重新加载" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf loadingRetryTapped];
        }]];
        [self presentViewController:tip animated:YES completion:nil];
    }
}

- (void)loadingRetryTapped {
    if (self.loadingFinished) {
        return;
    }
    self.loadingRetryButton.hidden = YES;
    self.loadingSubtitleLabel.text = @"正在重新打开 muse.ai…";
    [self.loadingSpinner startAnimating];
    gMDBootstrapURLLaunched = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MDScheduleInitialURL();
    });
}

- (void)finishLoadingOverlay {
    if (self.loadingFinished) {
        return;
    }
    self.loadingFinished = YES;
    MDLogRelaunch([NSString stringWithFormat:@"main: page ready after %.2fs", CFAbsoluteTimeGetCurrent() - gMDProcessStartTime]);
    [self.loadingTimer invalidate];
    self.loadingTimer = nil;
    [self.loadingSpinner stopAnimating];
    UIView *overlay = self.loadingOverlay;
    if (!overlay || overlay.superview == nil) {
        return;
    }
    if (overlay.hidden || overlay.alpha < 0.01) {
        [overlay removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.08 animations:^{
        overlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
    }];
}

- (void)barNeedsRefresh {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isViewLoaded) {
            [self refreshBar];
        }
    });
}

- (void)refreshBar {
    if (!self.barScrollView) {
        return;
    }
    for (UIView *subview in [self.barScrollView.subviews copy]) {
        [subview removeFromSuperview];
    }
    MDStore *store = [MDStore shared];
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (NSNumber *number in [store slotIDs]) {
        UIView *item = [self barItemForSlot:number.integerValue];
        [self.barScrollView addSubview:item];
        [items addObject:item];
    }
    if (store.canAddSlot) {
        UIView *plus = [self plusItem];
        [self.barScrollView addSubview:plus];
        [items addObject:plus];
    }
    self.barItems = items;
    [self refreshFloatingBall];
    [self.view setNeedsLayout];
}

static UIColor *MDRemainingColor(double remaining) {
    if (remaining <= 20.0) {
        return MDAdaptiveColor(0xD8452F, 0xFF6B5A);
    }
    if (remaining <= 50.0) {
        return MDAdaptiveColor(0xC77700, 0xFFB020);
    }
    return MDAdaptiveColor(0x2FA84F, 0x3DDC84);
}

- (UIButton *)settingsButton {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = MDAdaptiveColor(0xEAF2FF, 0x1B2C48);
    b.layer.cornerRadius = 17.0;
    b.layer.borderWidth = 0.8;
    b.layer.borderColor = MDAdaptiveColor(0xADC9FF, 0x3D6FC0).CGColor;
    UIImage *img = [UIImage systemImageNamed:@"gearshape.fill"];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
        img = [img imageWithConfiguration:cfg];
    }
    [b setImage:img forState:UIControlStateNormal];
    b.tintColor = MDAdaptiveColor(0x007AFF, 0x4DA3FF);
    b.accessibilityLabel = @"设置";
    [b addTarget:self action:@selector(openSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)setupNavButtons {
    UIButton *settings = [self settingsButton];
    self.barNavButtons = @[settings];
    [self.barEffect addSubview:settings];
    settings.hidden = YES;
}

- (void)toggleBarExpanded {
    [self setBarExpanded:!self.barExpanded animated:YES];
}

- (void)collapseBarTapped {
    [self setBarExpanded:NO animated:YES];
}

- (void)autoCollapseBar {
    if (self.barExpanded) {
        [self setBarExpanded:NO animated:YES];
    }
}

- (void)setBarExpanded:(BOOL)expanded animated:(BOOL)animated {
    if (self.barExpanded == expanded) {
        return;
    }
    self.barExpanded = expanded;
    if (expanded) {
        if (!self.dismissCatcher) {
            self.dismissCatcher = [[UIControl alloc] initWithFrame:CGRectZero];
            self.dismissCatcher.backgroundColor = [UIColor clearColor];
            self.dismissCatcher.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [self.dismissCatcher addTarget:self action:@selector(collapseBarTapped) forControlEvents:UIControlEventTouchUpInside];
        }
        self.dismissCatcher.frame = self.view.bounds;
        [self.view insertSubview:self.dismissCatcher belowSubview:self.barEffect];
        self.floatingBall.hidden = YES;
        self.barCluster.hidden = NO;
        for (UIButton *b in self.barNavButtons) {
            b.hidden = NO;
        }
        [self layoutBar];
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(autoCollapseBar) object:nil];
        if (animated) {
            self.barCluster.alpha = 0.0;
            self.barCluster.transform = CGAffineTransformMakeTranslation(0, -6.0);
            for (UIButton *b in self.barNavButtons) {
                b.alpha = 0.0;
            }
            [UIView animateWithDuration:0.2 animations:^{
                self.barCluster.alpha = 1.0;
                self.barCluster.transform = CGAffineTransformIdentity;
                for (UIButton *b in self.barNavButtons) {
                    b.alpha = 1.0;
                }
            }];
        } else {
            self.barCluster.alpha = 1.0;
            self.barCluster.transform = CGAffineTransformIdentity;
            for (UIButton *b in self.barNavButtons) {
                b.alpha = 1.0;
            }
        }
        [self performSelector:@selector(autoCollapseBar) withObject:nil afterDelay:10.0];
    } else {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(autoCollapseBar) object:nil];
        [self.dismissCatcher removeFromSuperview];
        void (^finish)(void) = ^{
            self.barCluster.hidden = YES;
            self.barCluster.transform = CGAffineTransformIdentity;
            self.barCluster.alpha = 1.0;
            for (UIButton *b in self.barNavButtons) {
                b.hidden = YES;
                b.alpha = 1.0;
            }
            self.floatingBall.hidden = NO;
        };
        if (animated) {
            [UIView animateWithDuration:0.16 animations:^{
                self.barCluster.alpha = 0.0;
                self.barCluster.transform = CGAffineTransformMakeTranslation(0, -6.0);
                for (UIButton *b in self.barNavButtons) {
                    b.alpha = 0.0;
                }
            } completion:^(BOOL finished2) {
                finish();
            }];
        } else {
            finish();
        }
    }
}

- (UIView *)avatarRingViewForSlot:(NSInteger)slot size:(CGFloat)side remaining:(double)remaining hasUsage:(BOOL)hasUsage {
    MDStore *store = [MDStore shared];
    UIColor *accent = MDColorFromHexString([store accentHexForSlot:slot], 1.0);
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(0, 0, side, side)];
    ring.userInteractionEnabled = NO;

    CAShapeLayer *track = [CAShapeLayer layer];
    track.frame = ring.bounds;
    CGFloat radius = (side - 2.6) / 2.0;
    UIBezierPath *circle = [UIBezierPath bezierPathWithArcCenter:CGPointMake(side / 2.0, side / 2.0)
                                                          radius:radius
                                                      startAngle:-M_PI_2
                                                        endAngle:3.0 * M_PI_2
                                                       clockwise:YES];
    track.path = circle.CGPath;
    track.fillColor = [UIColor clearColor].CGColor;
    track.strokeColor = MDAdaptiveColor(0xD8DADF, 0x3A3C42).CGColor;
    track.lineWidth = 2.4;
    [ring.layer addSublayer:track];

    if (hasUsage && remaining > 0.5) {
        CAShapeLayer *arc = [CAShapeLayer layer];
        arc.frame = ring.bounds;
        CGFloat endAngle = -M_PI_2 + 2.0 * M_PI * MIN(1.0, MAX(0.0, remaining / 100.0));
        UIBezierPath *arcPath = [UIBezierPath bezierPathWithArcCenter:CGPointMake(side / 2.0, side / 2.0)
                                                               radius:radius
                                                           startAngle:-M_PI_2
                                                             endAngle:endAngle
                                                            clockwise:YES];
        arc.path = arcPath.CGPath;
        arc.fillColor = [UIColor clearColor].CGColor;
        arc.strokeColor = MDRemainingColor(remaining).CGColor;
        arc.lineWidth = 2.6;
        arc.lineCap = kCALineCapRound;
        [ring.layer addSublayer:arc];
    }

    CGFloat inset = 3.4;
    CGFloat avatarSide = side - inset * 2.0;
    UIView *circleView = [[UIView alloc] initWithFrame:CGRectMake(inset, inset, avatarSide, avatarSide)];
    circleView.layer.cornerRadius = avatarSide / 2.0;
    circleView.layer.masksToBounds = YES;
    circleView.backgroundColor = [accent colorWithAlphaComponent:0.92];
    [ring addSubview:circleView];

    UIImageView *imageView = [[UIImageView alloc] initWithFrame:circleView.bounds];
    imageView.contentMode = UIViewContentModeScaleAspectFill;
    imageView.layer.cornerRadius = avatarSide / 2.0;
    imageView.layer.masksToBounds = YES;
    [circleView addSubview:imageView];

    UILabel *initial = [[UILabel alloc] initWithFrame:circleView.bounds];
    initial.textAlignment = NSTextAlignmentCenter;
    initial.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    initial.textColor = [UIColor whiteColor];
    [circleView addSubview:initial];
    MDApplyAvatarToViews(circleView, imageView, initial, slot);
    circleView.backgroundColor = [accent colorWithAlphaComponent:0.92];

    return ring;
}

- (UIView *)barItemForSlot:(NSInteger)slot {
    MDStore *store = [MDStore shared];
    BOOL active = ([store activeSlot] == slot);
    NSString *name = [store nameForSlot:slot];

    BOOL hasUsage = NO;
    double percent = MDUsagePercentForSlot(slot, &hasUsage);
    double remaining = hasUsage ? MAX(0.0, MIN(100.0, 100.0 - percent)) : -1.0;
    BOOL hasOnline = NO;
    BOOL online = MDUsageOnlineForSlot(slot, &hasOnline);

    CGFloat itemHeight = 42.0;
    CGFloat ringSide = 33.0;
    UIButton *item = [UIButton buttonWithType:UIButtonTypeCustom];
    item.frame = CGRectMake(0, 0, active ? 96.0 : 36.0, itemHeight);
    item.tag = slot;
    item.backgroundColor = [UIColor clearColor];
    item.accessibilityLabel = [NSString stringWithFormat:@"账号 %@", name];
    [item addTarget:self action:@selector(accountItemTapped:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(accountItemLongPressed:)];
    longPress.minimumPressDuration = 0.45;
    [item addGestureRecognizer:longPress];

    UIView *ring = [self avatarRingViewForSlot:slot size:ringSide remaining:remaining hasUsage:hasUsage];

    if (active) {
        UIColor *pillColor = MDAdaptiveColor(0xE4EEFF, 0x1B2C48);
        item.backgroundColor = pillColor;
        item.layer.cornerRadius = itemHeight / 2.0;
        item.layer.masksToBounds = YES;
        item.layer.borderWidth = 0.8;
        item.layer.borderColor = MDAdaptiveColor(0xADC9FF, 0x3D6FC0).CGColor;

        UIFont *nameFont = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        UIFont *usageFont = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        NSString *usageText = nil;
        if (hasUsage) {
            double rounded = round(remaining);
            if (fabs(remaining - rounded) < 0.05) {
                usageText = [NSString stringWithFormat:@"剩 %.0f%%", rounded];
            } else {
                usageText = [NSString stringWithFormat:@"剩 %.1f%%", remaining];
            }
        }
        CGFloat nameW = ceil([name sizeWithAttributes:@{NSFontAttributeName: nameFont}].width);
        CGFloat usageW = usageText.length ? ceil([usageText sizeWithAttributes:@{NSFontAttributeName: usageFont}].width) : 0.0;
        CGFloat textW = MIN(MAX(MAX(nameW, usageW), 24.0), 78.0);
        CGFloat pillW = 6.0 + ringSide + 6.0 + textW + 9.0;
        item.frame = CGRectMake(0, 0, pillW, itemHeight);

        ring.frame = CGRectMake(6.0, (itemHeight - ringSide) / 2.0, ringSide, ringSide);
        [item addSubview:ring];

        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(CGRectGetMaxX(ring.frame) - 11.2, CGRectGetMaxY(ring.frame) - 11.2, 10.4, 10.4)];
        dot.userInteractionEnabled = NO;
        dot.layer.cornerRadius = 5.2;
        dot.layer.borderWidth = 1.8;
        dot.layer.borderColor = MDAdaptiveColor(0xFFFFFF, 0x1B2C48).CGColor;
        dot.backgroundColor = online ? MDColorHex(MD_GREEN, 1.0) : MDAdaptiveColor(0xB4B7BD, 0x4A4F57);
        dot.hidden = !hasOnline;
        [item addSubview:dot];

        CGFloat textX = CGRectGetMaxX(ring.frame) + 6.0;
        UILabel *nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, hasUsage ? 4.5 : round((itemHeight - 18.0) / 2.0), textW, 18.0)];
        nameLabel.font = nameFont;
        nameLabel.textColor = MDAdaptiveColor(0x111111, 0xE9EBEE);
        nameLabel.text = name;
        nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        nameLabel.userInteractionEnabled = NO;
        [item addSubview:nameLabel];

        if (hasUsage) {
            UILabel *usageLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, 20.5, textW, 16.0)];
            usageLabel.font = usageFont;
            usageLabel.textColor = MDRemainingColor(remaining);
            usageLabel.text = usageText;
            usageLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            usageLabel.userInteractionEnabled = NO;
            [item addSubview:usageLabel];
        }
        return item;
    }

    ring.frame = CGRectMake((36.0 - ringSide) / 2.0, (itemHeight - ringSide) / 2.0, ringSide, ringSide);
    [item addSubview:ring];
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(CGRectGetMaxX(ring.frame) - 11.2, CGRectGetMaxY(ring.frame) - 11.2, 10.4, 10.4)];
    dot.userInteractionEnabled = NO;
    dot.layer.cornerRadius = 5.2;
    dot.layer.borderWidth = 1.8;
    dot.layer.borderColor = MDAdaptiveColor(0xFFFFFF, 0x1E1E20).CGColor;
    dot.backgroundColor = online ? MDColorHex(MD_GREEN, 1.0) : MDAdaptiveColor(0xB4B7BD, 0x4A4F57);
    dot.hidden = !hasOnline;
    [item addSubview:dot];
    return item;
}

- (UIView *)plusItem {
    UIButton *item = [UIButton buttonWithType:UIButtonTypeCustom];
    item.frame = CGRectMake(0, 0, 36.0, 42.0);
    item.backgroundColor = [UIColor clearColor];
    item.accessibilityLabel = @"新增账号";
    [item addTarget:self action:@selector(addAccountTapped) forControlEvents:UIControlEventTouchUpInside];
    UIView *circle = [[UIView alloc] initWithFrame:CGRectMake(1.5, 4.5, 33.0, 33.0)];
    circle.userInteractionEnabled = NO;
    circle.layer.cornerRadius = 16.5;
    circle.backgroundColor = MDAdaptiveColor(0xF0F1F3, 0x2C2C2E);
    circle.layer.borderWidth = 0.8;
    circle.layer.borderColor = MDAdaptiveColor(0xD8DADF, 0x3A3C42).CGColor;
    [item addSubview:circle];
    UIImageView *plus = [[UIImageView alloc] initWithFrame:CGRectMake(8.5, 8.5, 16.0, 16.0)];
    plus.image = [UIImage systemImageNamed:@"plus"];
    plus.contentMode = UIViewContentModeScaleAspectFit;
    plus.tintColor = MDAdaptiveColor(0x007AFF, 0x4DA3FF);
    [circle addSubview:plus];
    return item;
}

- (void)refreshFloatingBall {
    if (!self.floatingBall) {
        return;
    }
    for (UIView *sub in [self.floatingBall.subviews copy]) {
        [sub removeFromSuperview];
    }
    NSInteger slot = [MDStore shared].activeSlot;
    BOOL hasUsage = NO;
    double percent = MDUsagePercentForSlot(slot, &hasUsage);
    double remaining = hasUsage ? MAX(0.0, MIN(100.0, 100.0 - percent)) : -1.0;
    CGFloat ballSide = 36.0;
    UIView *ring = [self avatarRingViewForSlot:slot size:34.0 remaining:remaining hasUsage:hasUsage];
    ring.frame = CGRectMake(1.0, 1.0, 34.0, 34.0);
    [self.floatingBall addSubview:ring];

    if (hasUsage) {
        // 球心显示当前账号剩余额度百分比（悬浮球默认态）。
        UILabel *pct = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, ballSide, ballSide)];
        pct.textAlignment = NSTextAlignmentCenter;
        pct.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        pct.minimumScaleFactor = 0.7;
        pct.adjustsFontSizeToFitWidth = YES;
        pct.textColor = MDRemainingColor(remaining);
        pct.text = [NSString stringWithFormat:@"%.0f%%", remaining];
        pct.userInteractionEnabled = NO;
        pct.backgroundColor = MDAdaptiveColor(0xFFFFFF, 0x1C1C1E);
        pct.layer.cornerRadius = ballSide / 2.0;
        pct.layer.masksToBounds = YES;
        // 压在头像上做纯百分比球（不留头像），但缩到环内。
        pct.frame = CGRectMake(3.0, 3.0, ballSide - 6.0, ballSide - 6.0);
        pct.layer.cornerRadius = (ballSide - 6.0) / 2.0;
        [self.floatingBall addSubview:pct];
        self.floatingBall.accessibilityLabel = [NSString stringWithFormat:@"当前账号剩余 %.0f%%，点按展开", remaining];
    } else {
        self.floatingBall.accessibilityLabel = @"当前账号未获取到额度，点按展开";
    }

    BOOL hasOnline = NO;
    BOOL online = MDUsageOnlineForSlot(slot, &hasOnline);
    if (hasOnline) {
        UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(24.0, 24.0, 8.5, 8.5)];
        dot.userInteractionEnabled = NO;
        dot.layer.cornerRadius = 4.25;
        dot.layer.borderWidth = 1.5;
        dot.layer.borderColor = MDAdaptiveColor(0xFFFFFF, 0x1C1C1E).CGColor;
        dot.backgroundColor = online ? MDColorHex(MD_GREEN, 1.0) : MDAdaptiveColor(0xB4B7BD, 0x4A4F57);
        [self.floatingBall addSubview:dot];
    }
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutBar];
}

- (CGPoint)clampedBallCenter:(CGPoint)center bounds:(CGRect)bounds safe:(UIEdgeInsets)safe side:(CGFloat)side {
    CGFloat half = side / 2.0;
    CGFloat minX = 6.0 + half;
    CGFloat maxX = bounds.size.width - 6.0 - half;
    // 允许拖到屏幕最顶部（可进入状态栏区域），不再卡在安全区下方。
    CGFloat minY = half;
    CGFloat maxY = bounds.size.height - safe.bottom - 6.0 - half;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    center.x = MAX(minX, MIN(maxX, center.x));
    center.y = MAX(minY, MIN(maxY, center.y));
    return center;
}

- (void)ballPanned:(UIPanGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateBegan) {
        self.ballPanStartCenter = self.floatingBall.center;
        self.floatingBall.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [gr translationInView:self.view];
        CGPoint c = CGPointMake(self.ballPanStartCenter.x + t.x, self.ballPanStartCenter.y + t.y);
        c = [self clampedBallCenter:c bounds:self.view.bounds safe:self.view.safeAreaInsets side:36.0];
        self.floatingBall.center = c;
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        self.floatingBall.transform = CGAffineTransformIdentity;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:self.floatingBall.center.x forKey:@"musedock.ballCenterX"];
        [ud setDouble:self.floatingBall.center.y forKey:@"musedock.ballCenterY"];
        [ud synchronize];
        MDLogRelaunch([NSString stringWithFormat:@"ball moved to (%.1f, %.1f)", self.floatingBall.center.x, self.floatingBall.center.y]);
    }
}

- (void)layoutBar {
    if (!self.barEffect || self.barItems.count == 0) {
        return;
    }
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.view.safeAreaInsets;
    }
    self.barEffect.frame = bounds;

    CGFloat ballSide = 36.0;
    NSUserDefaults *ballDefaults = [NSUserDefaults standardUserDefaults];
    CGPoint ballCenter = CGPointMake(10.0 + ballSide / 2.0, safe.top + 4.0 + ballSide / 2.0);
    if ([ballDefaults objectForKey:@"musedock.ballCenterX"] != nil &&
        [ballDefaults objectForKey:@"musedock.ballCenterY"] != nil) {
        ballCenter = CGPointMake([ballDefaults doubleForKey:@"musedock.ballCenterX"],
                                 [ballDefaults doubleForKey:@"musedock.ballCenterY"]);
    }
    ballCenter = [self clampedBallCenter:ballCenter bounds:bounds safe:safe side:ballSide];
    self.floatingBall.frame = CGRectMake(ballCenter.x - ballSide / 2.0, ballCenter.y - ballSide / 2.0, ballSide, ballSide);

    CGFloat contentH = 42.0;
    CGFloat clusterH = 50.0;
    // 展开栏跟随悬浮球当前位置（垂直方向就近展开，不再固定跳到顶部）。
    CGFloat clusterTop = ballCenter.y - clusterH / 2.0;
    CGFloat minClusterTop = safe.top + 4.0;
    CGFloat maxClusterTop = bounds.size.height - safe.bottom - 4.0 - clusterH;
    if (maxClusterTop < minClusterTop) maxClusterTop = minClusterTop;
    clusterTop = MAX(minClusterTop, MIN(maxClusterTop, clusterTop));
    CGFloat spacing = 5.0;
    CGFloat cursor = 0.0;
    for (UIView *item in self.barItems) {
        CGFloat w = item.frame.size.width;
        CGFloat h = item.frame.size.height;
        item.frame = CGRectMake(cursor, round((contentH - h) / 2.0), w, h);
        cursor += w + spacing;
    }
    CGFloat contentW = self.barItems.count > 0 ? MAX(0.0, cursor - spacing) : 0.0;

    CGFloat btnW = 34.0;
    CGFloat btnH = 34.0;
    CGFloat btnGap = 2.0;
    CGFloat rightPad = 10.0;
    NSUInteger navCount = self.barNavButtons.count;
    CGFloat navWidth = navCount * btnW + (navCount > 0 ? (navCount - 1) * btnGap : 0.0);
    CGFloat navX = bounds.size.width - rightPad - navWidth;
    for (UIButton *b in self.barNavButtons) {
        b.frame = CGRectMake(navX, clusterTop + (clusterH - btnH) / 2.0, btnW, btnH);
        navX += btnW + btnGap;
    }

    CGFloat maxClusterW = MAX(0.0, bounds.size.width - 10.0 - 6.0 - rightPad - navWidth - 10.0);
    CGFloat clusterW = MIN(contentW + 9.0, maxClusterW);
    self.barCluster.frame = CGRectMake(10.0, clusterTop, clusterW, clusterH);
    self.barScrollView.frame = CGRectMake(3.0, (clusterH - contentH) / 2.0, MAX(0.0, clusterW - 9.0), contentH);
    self.barScrollView.contentSize = CGSizeMake(contentW, contentH);
    self.barScrollView.contentInset = UIEdgeInsetsZero;
    self.barScrollView.scrollEnabled = (contentW > MAX(0.0, clusterW - 9.0) + 0.5);
}

- (void)accountItemTapped:(UIButton *)sender {
    [self setBarExpanded:NO animated:NO];
    NSInteger slot = sender.tag;
    MDStore *store = [MDStore shared];
    if (slot == store.activeSlot) {
        [self openEditForSlot:slot];
    } else {
        [self confirmSwitchToSlot:slot];
    }
}

- (void)accountItemLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    [self setBarExpanded:NO animated:NO];
    UIView *item = recognizer.view;
    NSInteger slot = item.tag;
    MDStore *store = [MDStore shared];
    NSString *name = [store nameForSlot:slot];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"编辑账号（头像 / 名字）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf openEditForSlot:slot];
    }]];
    if (slot != store.activeSlot) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"切换到该账号"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf confirmSwitchToSlot:slot];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = item;
    sheet.popoverPresentationController.sourceRect = item.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)openEditForSlot:(NSInteger)slot {
    if (self.presentedViewController) {
        return;
    }
    [self.view.window makeKeyWindow];
    MDEditAccountViewController *edit = [[MDEditAccountViewController alloc] initWithSlot:slot];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:edit];
    MDConfigureDarkNavigation(nav);
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)openSettingsTapped {
    [self setBarExpanded:NO animated:YES];
    if (self.presentedViewController) {
        return;
    }
    [self.view.window makeKeyWindow];
    MDSettingsViewController *settings = [[MDSettingsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    MDConfigureDarkNavigation(nav);
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)confirmSwitchToSlot:(NSInteger)slot {
    MDStore *store = [MDStore shared];
    NSString *name = [store nameForSlot:slot];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"切换到「%@」？", name]
                                                                   message:@"切换后会自动重新打开并进入该账号。各账号的登录状态与数据互相独立。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出并切换" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [store setActiveSlot:slot];
        MDRelaunchApplication();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)addAccountTapped {
    [self setBarExpanded:NO animated:NO];
    MDStore *store = [MDStore shared];
    if (!store.canAddSlot) {
        return;
    }
    NSArray<NSNumber *> *slots = [store slotIDs];
    NSInteger nextSlot = 0;
    for (NSInteger candidate = 1; candidate <= kMDSlotCount; candidate++) {
        if (![slots containsObject:@(candidate)]) {
            nextSlot = candidate;
            break;
        }
    }
    if (nextSlot <= 0) {
        return;
    }
    NSString *name = [NSString stringWithFormat:@"Muse 账号 %ld", (long)nextSlot];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新增账号"
                                                                   message:[NSString stringWithFormat:@"将创建「%@」的独立 Gecko 环境并切换到该账号。应用会退出，重新点桌面图标打开即进入新账号。", name]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"新增并切换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSInteger added = [store addSlot];
        if (added <= 0) {
            return;
        }
        [store setActiveSlot:added];
        MDRelaunchApplication();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

static MDOverlayWindow *gMDOverlayWindow = nil;
static MDRootController *gMDRootController = nil;

static UIViewController *MDTopPresenter(void) {
    UIWindow *mainWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window == gMDOverlayWindow || window.hidden) {
                continue;
            }
            mainWindow = window;
            if (window.isKeyWindow) {
                break;
            }
        }
        if (mainWindow.isKeyWindow) {
            break;
        }
    }
    if (!mainWindow) {
        mainWindow = [UIApplication sharedApplication].keyWindow;
    }
    UIViewController *top = mainWindow.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

static UIViewController *MDFindBrowserViewControllerForLoad(UIViewController *vc) {
    if (!vc) {
        return nil;
    }
    if ([NSStringFromClass([vc class]) containsString:@"BrowserViewController"]) {
        return vc;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = MDFindBrowserViewControllerForLoad(child);
        if (found) {
            return found;
        }
    }
    return nil;
}

static UIViewController *MDCurrentBrowserViewControllerForLoad(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.windowLevel > UIWindowLevelNormal) {
                continue;
            }
            UIViewController *browserVC = MDFindBrowserViewControllerForLoad(window.rootViewController);
            if (browserVC) {
                return browserVC;
            }
        }
    }
    return nil;
}

static void MDWaitForMusePageAfterTrigger(NSInteger attempt, NSInteger ticks);
static void MDTryTriggerMuseTab(NSInteger attempt, NSInteger readyPolls);

static void MDWaitForMusePageAfterTrigger(NSInteger attempt, NSInteger ticks) {
    NSInteger slot = [MDStore shared].activeSlot;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.pageOpened.%ld", (long)slot];
    if ([defaults boolForKey:key]) {
        gMDBootstrapURLLaunched = NO;
        return;
    }
    if (MDLastPageHeartbeatTime() > gMDBootstrapBaseline) {
        [defaults setBool:YES forKey:key];
        [defaults synchronize];
        gMDBootstrapURLLaunched = NO;
        return;
    }
    // Wait up to ~20s for the page's content script heartbeat before treating
    // the new tab as failed. The old 8s retry fired while the first page was
    // still downloading over a proxy, opening duplicate tabs and making first
    // load even slower.
    if (ticks < 80) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MDWaitForMusePageAfterTrigger(attempt, ticks + 1);
        });
        return;
    }
    if (attempt < 1) {
        MDTryTriggerMuseTab(attempt + 1, 0);
        return;
    }
    gMDBootstrapURLLaunched = NO;
}

static void MDTryTriggerMuseTab(NSInteger attempt, NSInteger readyPolls) {
    NSInteger slot = [MDStore shared].activeSlot;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.pageOpened.%ld", (long)slot];
    if ([defaults boolForKey:key]) {
        gMDBootstrapURLLaunched = NO;
        return;
    }
    if (MDLastPageHeartbeatTime() > gMDBootstrapBaseline) {
        [defaults setBool:YES forKey:key];
        [defaults synchronize];
        gMDBootstrapURLLaunched = NO;
        return;
    }
    if (attempt > 1) {
        gMDBootstrapURLLaunched = NO;
        return;
    }
    UIViewController *browserVC = MDCurrentBrowserViewControllerForLoad();
    SEL selector = NSSelectorFromString(@"newTabKeyCommand:");
    if (!browserVC || browserVC.presentedViewController || ![browserVC respondsToSelector:selector]) {
        if (readyPolls < 100) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MDTryTriggerMuseTab(attempt, readyPolls + 1);
            });
        } else {
            gMDBootstrapURLLaunched = NO;
        }
        return;
    }
    UIKeyCommand *command = [UIKeyCommand keyCommandWithInput:@"t" modifierFlags:0 action:selector];
    MDLogRelaunch([NSString stringWithFormat:@"main: trigger muse tab attempt=%ld readyPolls=%ld at %.2fs",
                   (long)attempt, (long)readyPolls, CFAbsoluteTimeGetCurrent() - gMDProcessStartTime]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [(id)browserVC performSelector:selector withObject:command];
#pragma clang diagnostic pop
    // Only consider this account bootstrapped once a real page (content script)
    // has polled the control server; otherwise retry the new-tab command.
    MDWaitForMusePageAfterTrigger(attempt, 0);
}

// First launch of an account: Reynard's initial tab is blank and ignores the
// custom new-tab URL, which looked like a black screen with the chrome hidden.
// Trigger Reynard's own New Tab command (customURL = https://muse.ai/) and
// verify a real page heartbeat before marking this account bootstrapped.
static void MDScheduleInitialURL(void) {
    if (gMDBootstrapURLLaunched) {
        return;
    }
    NSInteger slot = [MDStore shared].activeSlot;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.pageOpened.%ld", (long)slot];
    if ([defaults boolForKey:key]) {
        return;
    }
    gMDBootstrapURLLaunched = YES;
    gMDBootstrapBaseline = CFAbsoluteTimeGetCurrent();
    // Start opening Muse as soon as the browser view controller is ready
    // instead of always burning a fixed 1.2s on every first account open.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MDTryTriggerMuseTab(0, 0);
    });
}
static void MDInstallRelaunchURLBridge(void);

// Keep photo-library uploads untouched, but normalize camera captures into a
// standard 8-bit sRGB bitmap before Reynard's FilePicker encodes them as JPEG.
// iOS camera UIImage objects can carry extended-range/wide-gamut pixel data
// that Gecko's local image preview renders as a black preview (the uploaded
// bytes still reach Muse correctly). Rendering through UIGraphicsImageRenderer
// with the Standard range also bakes EXIF orientation into the pixels.
static void (*gMDOrigImagePickerDidFinish)(id, SEL, UIImagePickerController *, NSDictionary *) = NULL;

static UIImage *MDNormalizeCameraPhoto(UIImage *image) {
    if (![image isKindOfClass:[UIImage class]]) {
        return nil;
    }
    CGSize size = image.size;
    if (size.width < 1.0 || size.height < 1.0) {
        return nil;
    }
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = image.scale > 0 ? image.scale : 1.0;
    format.opaque = YES;
    if (@available(iOS 12.0, *)) {
        format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    }
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *normalized = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor whiteColor] setFill];
        UIRectFill(CGRectMake(0, 0, size.width, size.height));
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    }];
    return normalized ?: image;
}

static void MDImagePickerDidFinishPicking(id self, SEL _cmd, UIImagePickerController *picker, NSDictionary *info) {
    NSDictionary *forward = info;
    @try {
        if (picker.sourceType == UIImagePickerControllerSourceTypeCamera && [info isKindOfClass:[NSDictionary class]]) {
            NSString *mediaType = info[@"UIImagePickerControllerMediaType"];
            BOOL isVideo = [mediaType isEqualToString:@"public.movie"] ||
                           info[@"UIImagePickerControllerMediaURL"] != nil;
            UIImage *original = info[@"UIImagePickerControllerOriginalImage"];
            if (!isVideo && [original isKindOfClass:[UIImage class]]) {
                UIImage *normalized = MDNormalizeCameraPhoto(original);
                UIImage *edited = info[@"UIImagePickerControllerEditedImage"];
                if ([edited isKindOfClass:[UIImage class]]) {
                    UIImage *fixedEdited = MDNormalizeCameraPhoto(edited);
                    if (fixedEdited) {
                        edited = fixedEdited;
                    }
                }
                if (normalized) {
                    NSMutableDictionary *mutable = [info mutableCopy];
                    mutable[@"UIImagePickerControllerOriginalImage"] = normalized;
                    if ([edited isKindOfClass:[UIImage class]]) {
                        mutable[@"UIImagePickerControllerEditedImage"] = edited;
                    }
                    // Force FilePicker to use the normalized imageData path.
                    [mutable removeObjectForKey:@"UIImagePickerControllerImageURL"];
                    [mutable removeObjectForKey:@"UIImagePickerControllerMediaURL"];
                    forward = [mutable copy];
                    MDLogRelaunch([NSString stringWithFormat:@"camera: normalized captured photo %.0fx%.0f",
                                   original.size.width, original.size.height]);
                }
            }
        }
    } @catch (NSException *exception) {
        forward = info;
    }
    if (gMDOrigImagePickerDidFinish) {
        gMDOrigImagePickerDidFinish(self, _cmd, picker, forward);
    }
}

static void MDInstallCameraPhotoNormalizer(void) {
    static BOOL installed = NO;
    static NSInteger attempts = 0;
    if (installed) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallCameraPhotoNormalizer();
        });
        return;
    }
    Class pickerClass = NSClassFromString(@"Reynard.FilePicker");
    if (!pickerClass) {
        pickerClass = NSClassFromString(@"_TtC7Reynard10FilePicker");
    }
    if (!pickerClass) {
        if (attempts++ < 50) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                MDInstallCameraPhotoNormalizer();
            });
        } else {
            MDLogRelaunch(@"camera: FilePicker class not found");
        }
        return;
    }
    SEL selector = NSSelectorFromString(@"imagePickerController:didFinishPickingMediaWithInfo:");
    Method method = class_getInstanceMethod(pickerClass, selector);
    if (!method) {
        MDLogRelaunch(@"camera: FilePicker imagePicker delegate method not found");
        return;
    }
    gMDOrigImagePickerDidFinish = (void *)method_getImplementation(method);
    method_setImplementation(method, (IMP)MDImagePickerDidFinishPicking);
    installed = YES;
    MDLogRelaunch([NSString stringWithFormat:@"camera: FilePicker normalizer installed cls=%s", class_getName(pickerClass)]);
}

static BOOL gMDDownloadPhotoObserverInstalled = NO;
static BOOL gMDPhotoAuthRequestInFlight = NO;
static BOOL gMDPhotoDeniedToastShown = NO;
static NSMutableSet *gMDSavingPhotoPaths = nil;

static BOOL MDIsDownloadedImageName(NSString *name) {
    NSString *ext = name.pathExtension.lowercaseString;
    static NSSet *extensions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithObjects:@"jpg", @"jpeg", @"png", @"webp", @"gif",
                      @"heic", @"heif", @"bmp", @"tif", @"tiff", nil];
    });
    return [extensions containsObject:ext];
}

static NSDictionary *MDDownloadSavedPhotosMap(void) {
    id value = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"musedock.downloadSavedPhotos"];
    return [value isKindOfClass:[NSDictionary class]] ? value : @{};
}

static void MDMarkDownloadSavedToPhotos(NSString *name, unsigned long long size) {
    NSMutableDictionary *map = [MDDownloadSavedPhotosMap() mutableCopy];
    map[name] = @(size);
    if (map.count > 400) {
        NSArray *keys = [map keysSortedByValueUsingComparator:^NSComparisonResult(id a, id b) {
            return [a compare:b];
        }];
        for (NSUInteger i = 0; i + 200 < keys.count; i++) {
            [map removeObjectForKey:keys[i]];
        }
    }
    [[NSUserDefaults standardUserDefaults] setObject:map forKey:@"musedock.downloadSavedPhotos"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static void MDPhotoLibrarySaveSucceeded(NSString *fileName, NSString *path, unsigned long long size) {
    if (gMDSavingPhotoPaths) {
        [gMDSavingPhotoPaths removeObject:path];
    }
    MDMarkDownloadSavedToPhotos(fileName, size);
    MDLogRelaunch([NSString stringWithFormat:@"download-save: saved %@ to Photos", fileName]);
    MDShowToast(@"已保存到相册");
}

static void MDPhotoLibrarySaveFailed(NSString *path, NSString *message) {
    if (gMDSavingPhotoPaths) {
        [gMDSavingPhotoPaths removeObject:path];
    }
    MDLogRelaunch([NSString stringWithFormat:@"download-save: failed %@ (%@)", path.lastPathComponent, message]);
    MDShowToast(@"保存到相册失败");
}

static void MDSaveImageFileToPhotos(NSString *path, NSString *fileName, unsigned long long size) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDSaveImageFileToPhotos(path, fileName, size);
        });
        return;
    }
    if (!gMDSavingPhotoPaths) {
        gMDSavingPhotoPaths = [NSMutableSet set];
    }
    if ([gMDSavingPhotoPaths containsObject:path]) {
        return;
    }
    [gMDSavingPhotoPaths addObject:path];

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
        PHAssetResourceCreationOptions *options = [[PHAssetResourceCreationOptions alloc] init];
        options.originalFilename = fileName;
        [request addResourceWithType:PHAssetResourceTypePhoto fileURL:fileURL options:options];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MDPhotoLibrarySaveSucceeded(fileName, path, size);
            });
            return;
        }
        // Some formats (e.g. WebP/GIF variants) cannot be added as original
        // resources on iOS 14; decode with UIImage and save the bitmap instead.
        UIImage *image = [UIImage imageWithContentsOfFile:path];
        if (!image) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MDPhotoLibrarySaveFailed(path, error.localizedDescription ?: @"decode failed");
            });
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromImage:image];
        } completionHandler:^(BOOL imageSuccess, NSError *imageError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (imageSuccess) {
                    MDPhotoLibrarySaveSucceeded(fileName, path, size);
                } else {
                    MDPhotoLibrarySaveFailed(path, imageError.localizedDescription ?: @"photo library error");
                }
            });
        }];
    }];
}

static void MDScanDownloadedImagesToPhotos(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDScanDownloadedImagesToPhotos();
        });
        return;
    }
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (documents.length == 0) {
        return;
    }
    NSString *downloadsDir = [documents stringByAppendingPathComponent:@"Downloads"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:downloadsDir error:nil];
    if (names.count == 0) {
        return;
    }
    NSDictionary *savedMap = MDDownloadSavedPhotosMap();
    NSMutableArray<NSDictionary *> *pending = [NSMutableArray array];
    for (NSString *name in names) {
        if (!MDIsDownloadedImageName(name)) {
            continue;
        }
        NSString *path = [downloadsDir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs) {
            continue;
        }
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        if (size == 0) {
            continue;
        }
        NSDate *modified = attrs[NSFileModificationDate];
        // Only import files downloaded while this process is running; do not
        // dump older Downloads into Photos on first launch/update.
        if (!modified || modified.timeIntervalSinceReferenceDate < gMDProcessStartTime - 1.5) {
            continue;
        }
        NSNumber *savedSize = savedMap[name];
        if ([savedSize isKindOfClass:[NSNumber class]] && savedSize.unsignedLongLongValue == size) {
            continue;
        }
        [pending addObject:@{@"path": path, @"name": name, @"size": @(size), @"mtime": modified ?: [NSDate date]}];
    }
    if (pending.count == 0) {
        return;
    }
    [pending sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"mtime"] compare:b[@"mtime"]];
    }];

    if (@available(iOS 14.0, *)) {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
        if (status == PHAuthorizationStatusNotDetermined) {
            if (gMDPhotoAuthRequestInFlight) {
                return;
            }
            gMDPhotoAuthRequestInFlight = YES;
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                                      handler:^(PHAuthorizationStatus newStatus) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    gMDPhotoAuthRequestInFlight = NO;
                    MDScanDownloadedImagesToPhotos();
                });
            }];
            return;
        }
        if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
            MDLogRelaunch(@"download-save: photo library add permission denied");
            if (!gMDPhotoDeniedToastShown) {
                gMDPhotoDeniedToastShown = YES;
                MDShowToast(@"请在设置中允许 Muse 访问相册");
            }
            return;
        }
    }

    for (NSDictionary *item in pending) {
        MDSaveImageFileToPhotos(item[@"path"], item[@"name"], [item[@"size"] unsignedLongLongValue]);
    }
}

static void MDInstallDownloadAutoSaveToPhotos(void) {
    if (gMDDownloadPhotoObserverInstalled) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallDownloadAutoSaveToPhotos();
        });
        return;
    }
    gMDDownloadPhotoObserverInstalled = YES;
    gMDSavingPhotoPaths = [NSMutableSet set];
    [[NSNotificationCenter defaultCenter] addObserverForName:@"DownloadStore.DidFinishLastDownload"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        // Give the final manifest/file write a moment to settle, then copy
        // newly downloaded images into the system Photos library.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            MDScanDownloadedImagesToPhotos();
        });
    }];
    MDLogRelaunch(@"download-save: Photos auto-save observer installed");
}

static BOOL MDViewControllerChainUsesMediaPicker(UIViewController *vc) {
    UIViewController *cur = vc;
    NSInteger guard = 0;
    while (cur && guard++ < 16) {
        NSString *name = NSStringFromClass([cur class]);
        if ([name containsString:@"ImagePicker"] || [name containsString:@"PHPicker"] ||
            [name containsString:@"DocumentPicker"] || [name containsString:@"QLPreview"] ||
            [name containsString:@"PhotoPicker"]) {
            return YES;
        }
        cur = cur.presentedViewController;
    }
    return NO;
}

static BOOL MDAnyWindowShowsMediaPicker(void) {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (!window || window == gMDOverlayWindow || window.hidden || window.alpha < 0.01) {
            continue;
        }
        UIViewController *root = window.rootViewController;
        if (!root) {
            continue;
        }
        if ([NSStringFromClass([root class]) containsString:@"ImagePicker"] ||
            MDViewControllerChainUsesMediaPicker(root)) {
            return YES;
        }
    }
    return NO;
}

static void MDUpdateOverlayForMediaPicker(void) {
    if (!gMDOverlayWindow) {
        return;
    }
    BOOL picker = MDAnyWindowShowsMediaPicker();
    if (picker && !gMDOverlayWindow.hidden) {
        // iOS 14 UIImagePickerController camera capture/confirmation renders
        // the photo preview in the presenting window; our Alert+1 overlay
        // window above it turned that preview black. Hide the overlay for the
        // whole picker session (camera, photo library, document picker).
        gMDOverlayWindow.hidden = YES;
        MDLogRelaunch(@"camera: overlay hidden during media picker");
    } else if (!picker && gMDOverlayWindow.hidden) {
        gMDOverlayWindow.hidden = NO;
        MDEnsureMainReynardWindowIsKey();
        MDLogRelaunch(@"camera: overlay restored after media picker");
    }
}

static void MDInstallCameraOverlayGuard(void) {
    static BOOL installed = NO;
    if (installed) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallCameraOverlayGuard();
        });
        return;
    }
    installed = YES;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.12 repeats:YES block:^(__unused NSTimer *t) {
        MDUpdateOverlayForMediaPicker();
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

static void MDInstallOverlay(void) {
    MDInstallRelaunchURLBridge();
    MDInstallCameraPhotoNormalizer();
    MDInstallCameraOverlayGuard();
    MDInstallDownloadAutoSaveToPhotos();
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallOverlay();
        });
        return;
    }
    MDScheduleInitialURL();
    MDEnsureMainReynardWindowIsKey();
    if (gMDOverlayWindow) {
        return;
    }
    UIWindowScene *scene = nil;
    for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
        if ([candidate isKindOfClass:[UIWindowScene class]] &&
            candidate.activationState != UISceneActivationStateUnattached) {
            scene = (UIWindowScene *)candidate;
            break;
        }
    }
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MDInstallOverlay();
        });
        return;
    }
    gMDOverlayWindow = [[MDOverlayWindow alloc] initWithWindowScene:scene];
    gMDOverlayWindow.frame = scene.coordinateSpace.bounds;
    gMDOverlayWindow.windowLevel = UIWindowLevelAlert + 1.0;
    gMDOverlayWindow.backgroundColor = [UIColor clearColor];
    // A clear UIWindow still defaults to opaque=YES; camera photo review
    // (UIImagePickerController preview) renders in the main window below our
    // Alert+1 overlay and appeared pure black. Fully non-opaque overlay.
    gMDOverlayWindow.opaque = NO;
    gMDOverlayWindow.layer.opaque = NO;
    gMDRootController = [[MDRootController alloc] init];
    gMDOverlayWindow.rootViewController = gMDRootController;
    gMDRootController.view.opaque = NO;
    gMDRootController.view.backgroundColor = [UIColor clearColor];
    gMDRootController.view.layer.opaque = NO;
    gMDOverlayWindow.hidden = NO;
    MDEnsureMainReynardWindowIsKey();
    MDApplyStoredAppearance();
    MDInstallFullscreenChromeHider();
}

// MARK: - TrollSlice / single-dylib relaunch bridge
// musedock://relaunch?bundle=<bundleid>：其它 App 的单 dylib 插件（沙盒无法
// 执行容器内助手/自派生）可先切到 MuseDock，本 App 活跃后等待旧进程退出并
// 用 SpringBoard/LSApplicationWorkspace 重新拉起目标 App。
static BOOL MDLaunchSelfViaWorkspaceForBundle(NSString *bundleID);

static void MDLaunchOtherBundle(NSString *bundleID) {
    if (bundleID.length == 0) return;
    MDLogRelaunch([NSString stringWithFormat:@"bridge: launch target %@", bundleID]);
    for (int attempt = 0; attempt < 8; attempt++) {
        void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
        int rc = -999;
        typedef int (*MDLaunchFn)(CFStringRef, Boolean);
        MDLaunchFn launch = sbs ? (MDLaunchFn)dlsym(sbs, "SBSLaunchApplicationWithIdentifier") : NULL;
        if (launch) {
            rc = launch((__bridge CFStringRef)bundleID, false);
        }
        MDLogRelaunch([NSString stringWithFormat:@"bridge: attempt=%d sbs rc=%d errno=%d", attempt, rc, errno]);
        usleep(450000);
        pid_t pid = 0;
        if (sbs) {
            typedef pid_t (*MDPidFn)(CFStringRef);
            MDPidFn pidFn = (MDPidFn)dlsym(sbs, "SBSProcessIDForDisplayIdentifier");
            if (pidFn) pid = pidFn((__bridge CFStringRef)bundleID);
        }
        if (pid > 0) {
            MDLogRelaunch([NSString stringWithFormat:@"bridge: launched via SBS pid=%d", pid]);
            return;
        }
        MDLaunchSelfViaWorkspaceForBundle(bundleID);
        usleep(550000);
        pid = 0;
        if (sbs) {
            typedef pid_t (*MDPidFn)(CFStringRef);
            MDPidFn pidFn = (MDPidFn)dlsym(sbs, "SBSProcessIDForDisplayIdentifier");
            if (pidFn) pid = pidFn((__bridge CFStringRef)bundleID);
        }
        if (pid > 0) {
            MDLogRelaunch([NSString stringWithFormat:@"bridge: launched via workspace pid=%d", pid]);
            return;
        }
        usleep(300000);
    }
    MDLogRelaunch(@"bridge: launch target failed after retries");
}

static BOOL MDLaunchSelfViaWorkspaceForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) {
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    if (!workspaceClass) {
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    id workspace = nil;
    if (workspaceClass && [workspaceClass respondsToSelector:@selector(defaultWorkspace)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        workspace = [(id)workspaceClass performSelector:@selector(defaultWorkspace)];
#pragma clang diagnostic pop
    }
    SEL sel = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (workspace && [workspace respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [workspace performSelector:sel withObject:bundleID];
#pragma clang diagnostic pop
        return YES;
    }
    return NO;
}

static void MDHandleRelaunchURLContexts(NSSet *contexts) {
    for (UIOpenURLContext *ctx in contexts) {
        NSURL *url = ctx.URL;
        if (![url.scheme.lowercaseString isEqualToString:@"musedock"]) continue;
        NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        NSString *host = components.host.lowercaseString ?: @"";
        NSString *path = components.path ?: @"";
        if (!([host isEqualToString:@"relaunch"] || [path isEqualToString:@"/relaunch"])) continue;
        NSString *bundle = nil;
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"bundle"]) {
                bundle = item.value;
                break;
            }
        }
        if (bundle.length == 0) continue;
        if ([bundle isEqualToString:[NSBundle mainBundle].bundleIdentifier]) continue;
        MDLogRelaunch([NSString stringWithFormat:@"bridge: got relaunch url bundle=%@", bundle]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.95 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MDLaunchOtherBundle(bundle);
        });
    }
}

static void (*gMDBridgeOrigOpenURLContexts)(id, SEL, UIScene *, NSSet *) = NULL;
static void MDBridgeOpenURLContexts(id self, SEL _cmd, UIScene *scene, NSSet *contexts) {
    if (gMDBridgeOrigOpenURLContexts) {
        gMDBridgeOrigOpenURLContexts(self, _cmd, scene, contexts);
    }
    MDHandleRelaunchURLContexts(contexts);
}

static void (*gMDBridgeOrigWillConnect)(id, SEL, UIScene *, UISceneSession *, UISceneConnectionOptions *) = NULL;
static void MDBridgeWillConnect(id self, SEL _cmd, UIScene *scene, UISceneSession *session, UISceneConnectionOptions *options) {
    if (gMDBridgeOrigWillConnect) {
        gMDBridgeOrigWillConnect(self, _cmd, scene, session, options);
    }
    MDHandleRelaunchURLContexts(options.URLContexts);
}

static void MDInstallRelaunchURLBridge(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"Reynard.SceneDelegate");
    if (!cls) {
        MDLogRelaunch(@"bridge: SceneDelegate class not found yet");
        return;
    }
    Method openURL = class_getInstanceMethod(cls, NSSelectorFromString(@"scene:openURLContexts:"));
    if (openURL) {
        gMDBridgeOrigOpenURLContexts = (void *)method_getImplementation(openURL);
        method_setImplementation(openURL, (IMP)MDBridgeOpenURLContexts);
    }
    Method willConnect = class_getInstanceMethod(cls, NSSelectorFromString(@"scene:willConnectToSession:options:"));
    if (willConnect) {
        gMDBridgeOrigWillConnect = (void *)method_getImplementation(willConnect);
        method_setImplementation(willConnect, (IMP)MDBridgeWillConnect);
    }
    MDLogRelaunch([NSString stringWithFormat:@"bridge: swizzled openURL=%p willConnect=%p", openURL, willConnect]);
    if (openURL || willConnect) installed = YES;
}
__attribute__((constructor))
static void MDInit(void) {
    @autoreleasepool {
        gMDProcessStartTime = CFAbsoluteTimeGetCurrent();
        MDInstallRelaunchURLBridge();
        if (getenv("MUSEDOCK_RELAUNCHER") != NULL) {
            MDRelaunchHelperRun();
        }
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:@"lastTab" forKey:@"default.HomepageSettings.openingScreen"];
        [defaults setObject:@"customURL" forKey:@"default.NewTabSettings.newTabDisplayOption"];
        [defaults setObject:@"https://muse.ai/" forKey:@"default.NewTabSettings.customNewTabURL"];
        [defaults synchronize];

        MDPrepareSlot([MDStore shared].activeSlot);

        static id finishObserver = nil;
        static id activeObserver = nil;
        finishObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                                           object:nil
                                                                            queue:[NSOperationQueue mainQueue]
                                                                       usingBlock:^(NSNotification *note) {
            MDInstallOverlay();
        }];
        activeObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                                           object:nil
                                                                            queue:[NSOperationQueue mainQueue]
                                                                       usingBlock:^(NSNotification *note) {
            MDInstallOverlay();
        }];
    }
}
