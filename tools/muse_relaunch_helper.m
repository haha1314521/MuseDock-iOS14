#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <unistd.h>
#import <signal.h>
#import <stdlib.h>
#import <errno.h>
#import <string.h>
#import <sys/types.h>

static NSString *gMDLogPath = nil;

static void MDWriteLog(NSString *line) {
    if (gMDLogPath.length == 0 || line.length == 0) {
        return;
    }
    @try {
        double ts = [[NSDate date] timeIntervalSince1970];
        NSString *text = [NSString stringWithFormat:@"[%.3f] %@\n", ts, line];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:gMDLogPath]) {
            [fm createFileAtPath:gMDLogPath contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gMDLogPath];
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

static void *MDSpringBoardServices(void) {
    static void *handle = NULL;
    if (!handle) {
        handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    }
    return handle;
}

static pid_t MDProcessIDForBundle(NSString *bundleID) {
    void *sbs = MDSpringBoardServices();
    if (!sbs) {
        return 0;
    }
    typedef pid_t (*MDPidFn)(CFStringRef);
    MDPidFn fn = (MDPidFn)dlsym(sbs, "SBSProcessIDForDisplayIdentifier");
    if (!fn) {
        return 0;
    }
    return fn((__bridge CFStringRef)bundleID);
}

static id MDDefaultWorkspace(void) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) {
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    if (!workspaceClass) {
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    }
    if (workspaceClass && [workspaceClass respondsToSelector:@selector(defaultWorkspace)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        return [(id)workspaceClass performSelector:@selector(defaultWorkspace)];
#pragma clang diagnostic pop
    }
    return nil;
}

static BOOL MDLaunchViaSBS(NSString *bundleID) {
    void *sbs = MDSpringBoardServices();
    if (!sbs) {
        MDWriteLog(@"helper: SpringBoardServices dlopen failed");
        return NO;
    }
    typedef int (*MDLaunchFn)(CFStringRef, Boolean);
    MDLaunchFn launch = (MDLaunchFn)dlsym(sbs, "SBSLaunchApplicationWithIdentifier");
    if (!launch) {
        MDWriteLog(@"helper: SBSLaunchApplicationWithIdentifier missing");
        return NO;
    }
    int err = launch((__bridge CFStringRef)bundleID, false);
    MDWriteLog([NSString stringWithFormat:@"helper: SBSLaunchApplicationWithIdentifier err=%d", err]);
    return err == 0;
}

static BOOL MDLaunchViaWorkspace(NSString *bundleID) {
    id workspace = MDDefaultWorkspace();
    if (!workspace) {
        MDWriteLog(@"helper: LSApplicationWorkspace missing");
        return NO;
    }
    SEL sel = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (![workspace respondsToSelector:sel]) {
        MDWriteLog(@"helper: openApplicationWithBundleID missing");
        return NO;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [workspace performSelector:sel withObject:bundleID];
#pragma clang diagnostic pop
    MDWriteLog(@"helper: openApplicationWithBundleID called");
    return YES;
}

static BOOL MDLaunchViaURL(NSString *scheme) {
    id workspace = MDDefaultWorkspace();
    if (!workspace) {
        return NO;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@://relaunch", scheme]];
    if (!url) {
        return NO;
    }
    SEL sensitive = NSSelectorFromString(@"openSensitiveURL:withOptions:");
    if ([workspace respondsToSelector:sensitive]) {
        typedef BOOL (*MDOpenSensitiveFn)(id, SEL, NSURL *, NSDictionary *);
        MDOpenSensitiveFn fn = (MDOpenSensitiveFn)[workspace methodForSelector:sensitive];
        BOOL ok = fn(workspace, sensitive, url, @{});
        MDWriteLog([NSString stringWithFormat:@"helper: openSensitiveURL %@ ok=%d", scheme, ok]);
        if (ok) {
            return YES;
        }
    }
    SEL openURL = NSSelectorFromString(@"openURL:");
    if ([workspace respondsToSelector:openURL]) {
        typedef BOOL (*MDOpenURLFn)(id, SEL, NSURL *);
        MDOpenURLFn fn = (MDOpenURLFn)[workspace methodForSelector:openURL];
        BOOL ok = fn(workspace, openURL, url);
        MDWriteLog([NSString stringWithFormat:@"helper: openURL %@ ok=%d", scheme, ok]);
        if (ok) {
            return YES;
        }
    }
    SEL openURL2 = NSSelectorFromString(@"openURL:withOptions:");
    if ([workspace respondsToSelector:openURL2]) {
        typedef BOOL (*MDOpenURLOptsFn)(id, SEL, NSURL *, NSDictionary *);
        MDOpenURLOptsFn fn = (MDOpenURLOptsFn)[workspace methodForSelector:openURL2];
        BOOL ok = fn(workspace, openURL2, url, nil);
        MDWriteLog([NSString stringWithFormat:@"helper: openURL:withOptions %@ ok=%d", scheme, ok]);
        if (ok) {
            return YES;
        }
    }
    return NO;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // Detach from the app's process group so SpringBoard/TrollStore does
        // not tear this helper down together with the exiting app process.
        setpgid(0, 0);

        NSString *bundleID = nil;
        const char *overrideID = getenv("MUSEDOCK_BUNDLE_ID");
        if (overrideID && overrideID[0]) {
            bundleID = [NSString stringWithUTF8String:overrideID];
        } else if (argc > 1) {
            bundleID = [NSString stringWithUTF8String:argv[1]];
        }
        if (bundleID.length == 0) {
            bundleID = @"com.haha1314521.musedock";
        }
        if (argc > 2) {
            gMDLogPath = [NSString stringWithUTF8String:argv[2]];
        }
        NSString *urlScheme = @"musedock";
        const char *overrideScheme = getenv("MUSEDOCK_URL_SCHEME");
        if (overrideScheme && overrideScheme[0]) {
            urlScheme = [NSString stringWithUTF8String:overrideScheme];
        }

        pid_t appPID = getppid();
        MDWriteLog([NSString stringWithFormat:@"helper: start pid=%d apppid=%d bundle=%@", getpid(), appPID, bundleID]);

        // Wait for the old app process to actually exit. Gecko teardown may
        // delay exit(); launching before that just re-activates the dying app.
        pid_t currentParent = appPID;
        if (appPID > 1) {
            for (int i = 0; i < 80; i++) {
                usleep(100000);
                currentParent = getppid();
                if (currentParent != appPID) {
                    break;
                }
                if (kill(appPID, 0) != 0 && errno == ESRCH) {
                    break;
                }
            }
        }
        MDWriteLog([NSString stringWithFormat:@"helper: old app gone ppid=%d", currentParent]);
        usleep(350000);

        BOOL launched = NO;
        for (int attempt = 0; attempt < 8 && !launched; attempt++) {
            MDWriteLog([NSString stringWithFormat:@"helper: attempt=%d", attempt]);

            MDLaunchViaSBS(bundleID);
            usleep(450000);
            pid_t pid = MDProcessIDForBundle(bundleID);
            if (pid > 0 && pid != appPID) {
                MDWriteLog([NSString stringWithFormat:@"helper: launched via SBS newpid=%d", pid]);
                launched = YES;
                break;
            }

            MDLaunchViaWorkspace(bundleID);
            usleep(450000);
            pid = MDProcessIDForBundle(bundleID);
            if (pid > 0 && pid != appPID) {
                MDWriteLog([NSString stringWithFormat:@"helper: launched via workspace newpid=%d", pid]);
                launched = YES;
                break;
            }

            MDLaunchViaURL(urlScheme);
            usleep(500000);
            pid = MDProcessIDForBundle(bundleID);
            if (pid > 0 && pid != appPID) {
                MDWriteLog([NSString stringWithFormat:@"helper: launched via URL newpid=%d", pid]);
                launched = YES;
                break;
            }

            usleep(350000);
        }
        MDWriteLog([NSString stringWithFormat:@"helper: done launched=%d", launched]);
        usleep(200000);
    }
    return 0;
}
