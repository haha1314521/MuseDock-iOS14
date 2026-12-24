#import "muse_fullscreen.h"

#import <UIKit/UIKit.h>
#import "muse_gestures.h"

static __weak UIView *gMDChromeView = nil;
static __weak UIView *gMDTopToolbar = nil;
static __weak UIView *gMDBottomToolbar = nil;
static __weak UIView *gMDFullRootView = nil;
static __weak UIView *gMDFullContentView = nil;
static NSLayoutConstraint *gMDFullTopConstraint = nil;
static NSLayoutConstraint *gMDFullBottomConstraint = nil;
static NSTimer *gMDFullscreenTimer = nil;

static BOOL MDClassContains(id object, NSString *needle) {
    if (!object) {
        return NO;
    }
    NSString *name = NSStringFromClass([object class]);
    return [name containsString:needle];
}

static void MDCollectViews(UIView *view, NSString *needle, NSMutableArray<UIView *> *out) {
    if (!view) {
        return;
    }
    if (MDClassContains(view, needle)) {
        [out addObject:view];
    }
    for (UIView *subview in view.subviews) {
        MDCollectViews(subview, needle, out);
    }
}

static UIWindow *MDNormalMainWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.windowLevel > UIWindowLevelNormal || window.hidden) {
                continue;
            }
            UIViewController *root = window.rootViewController;
            if (root && MDClassContains(root, @"BrowserViewController")) {
                return window;
            }
            if (root && MDClassContains(root.view, @"BrowserChrome")) {
                return window;
            }
        }
    }
    return nil;
}

static void MDZeroToolbar(UIView *toolbar) {
    if (!toolbar) {
        return;
    }
    toolbar.hidden = YES;
    toolbar.alpha = 0.0;
    toolbar.transform = CGAffineTransformIdentity;
    toolbar.bounds = CGRectZero;
    toolbar.frame = CGRectZero;
}

static void MDEnforceFullscreen(void) {
    UIWindow *window = MDNormalMainWindow();
    UIViewController *rootVC = window.rootViewController;
    UIView *rootView = rootVC.view;
    if (!rootView) {
        return;
    }

    // 1. Locate/remove BrowserChrome and collapse its toolbars to zero height
    //    so ToolbarController reports zero toolbar insets to Gecko.
    UIView *chrome = gMDChromeView;
    if (!chrome || chrome.superview == nil) {
        NSMutableArray<UIView *> *found = [NSMutableArray array];
        MDCollectViews(rootView, @"BrowserChrome", found);
        if (found.count > 0) {
            chrome = found.firstObject;
            gMDChromeView = chrome;
        }
    }
    if (chrome && chrome.superview != nil) {
        NSMutableArray<UIView *> *tops = [NSMutableArray array];
        MDCollectViews(chrome, @"TopToolbar", tops);
        NSMutableArray<UIView *> *bottoms = [NSMutableArray array];
        MDCollectViews(chrome, @"BottomToolbar", bottoms);
        gMDTopToolbar = tops.firstObject;
        gMDBottomToolbar = bottoms.firstObject;
        MDZeroToolbar(gMDTopToolbar);
        MDZeroToolbar(gMDBottomToolbar);
        [chrome removeFromSuperview];
    } else {
        MDZeroToolbar(gMDTopToolbar);
        MDZeroToolbar(gMDBottomToolbar);
    }

    // 2. Find Reynard's ContentView (direct subview of the browser VC view).
    UIView *contentView = nil;
    for (UIView *subview in rootView.subviews) {
        if (MDClassContains(subview, @"ContentView") && !MDClassContains(subview, @"Overlay")) {
            contentView = subview;
            break;
        }
    }
    if (!contentView) {
        return;
    }

    if (gMDFullRootView != rootView || gMDFullContentView != contentView) {
        gMDFullRootView = rootView;
        gMDFullContentView = contentView;
        gMDFullTopConstraint = nil;
        gMDFullBottomConstraint = nil;
    }

    // Remove contentView constraints that still attach it to the hidden chrome
    // or keep it below the safe area top / browser toolbar.
    for (NSLayoutConstraint *constraint in [rootView.constraints copy]) {
        if (constraint == gMDFullTopConstraint || constraint == gMDFullBottomConstraint) {
            continue;
        }
        BOOL involvesContent = (constraint.firstItem == contentView || constraint.secondItem == contentView);
        if (!involvesContent) {
            continue;
        }
        NSLayoutAttribute first = constraint.firstAttribute;
        NSLayoutAttribute second = constraint.secondAttribute;
        BOOL vertical = (first == NSLayoutAttributeTop || first == NSLayoutAttributeBottom ||
                         second == NSLayoutAttributeTop || second == NSLayoutAttributeBottom);
        if (vertical) {
            constraint.active = NO;
        }
    }

    BOOL changed = NO;
    if (!gMDFullTopConstraint || !gMDFullTopConstraint.active) {
        gMDFullTopConstraint = [contentView.topAnchor constraintEqualToAnchor:rootView.safeAreaLayoutGuide.topAnchor];
        gMDFullTopConstraint.priority = 999.0f;
        gMDFullTopConstraint.active = YES;
        changed = YES;
    }
    if (!gMDFullBottomConstraint || !gMDFullBottomConstraint.active) {
        gMDFullBottomConstraint = [contentView.bottomAnchor constraintEqualToAnchor:rootView.bottomAnchor];
        gMDFullBottomConstraint.priority = 999.0f;
        gMDFullBottomConstraint.active = YES;
        changed = YES;
    }
    if (changed) {
        [rootView setNeedsLayout];
    }
}

void MDInstallFullscreenChromeHider(void) {
    static BOOL installed = NO;
    if (installed) {
        return;
    }
    installed = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        MDEnforceFullscreen();
        MDInstallNavigationGestures();
        gMDFullscreenTimer = [NSTimer timerWithTimeInterval:0.4
                                                   repeats:YES
                                                     block:^(NSTimer *timer) {
            MDEnforceFullscreen();
        }];
        [[NSRunLoop mainRunLoop] addTimer:gMDFullscreenTimer forMode:NSRunLoopCommonModes];
    });
}
