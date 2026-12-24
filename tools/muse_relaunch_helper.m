#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <unistd.h>
#include <stdlib.h>

static BOOL MDLaunchBundle(NSString *bundleID) {
    void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    if (sbs) {
        typedef int (*MDLaunchFn)(CFStringRef, Boolean);
        MDLaunchFn launch = (MDLaunchFn)dlsym(sbs, "SBSLaunchApplicationWithIdentifier");
        if (launch) {
            int err = launch((__bridge CFStringRef)bundleID, false);
            if (err == 0) {
                return YES;
            }
            NSLog(@"[MuseDock] SBSLaunchApplicationWithIdentifier failed: %d", err);
        }
    }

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
        id workspace = [(id)workspaceClass performSelector:@selector(defaultWorkspace)];
#pragma clang diagnostic pop
        SEL selector = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (workspace && [workspace respondsToSelector:selector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [(id)workspace performSelector:selector withObject:bundleID];
#pragma clang diagnostic pop
            return YES;
        }
    }
    return NO;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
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
        // Let the foreground app finish exiting and leave the home screen idle
        // for a moment before asking SpringBoard / LaunchServices to open it.
        usleep(1100000);
        for (int attempt = 0; attempt < 5; attempt++) {
            if (MDLaunchBundle(bundleID)) {
                break;
            }
            usleep(500000);
        }
        usleep(600000);
    }
    return 0;
}
