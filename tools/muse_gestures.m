#import "muse_gestures.h"

#import <UIKit/UIKit.h>
#import "muse_usage.h"

typedef NS_ENUM(NSInteger, MDNavAction) {
    MDNavReload = 0,
    MDNavForward = 1,
    MDNavBack = 2,
};

static BOOL gMDKeyboardVisible = NO;
static __weak UIWindow *gMDGestureWindow = nil;
static id gMDGestureHandler = nil;
static NSTimer *gMDGestureTimer = nil;
static NSInteger gMDHudGeneration = 0;

#pragma mark - Helpers

static NSString *MDClassName(id object) {
    return object ? NSStringFromClass([object class]) : @"";
}

static UIViewController *MDFindBrowserViewController(UIViewController *vc) {
    if (!vc) {
        return nil;
    }
    if ([MDClassName(vc) containsString:@"BrowserViewController"]) {
        return vc;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = MDFindBrowserViewController(child);
        if (found) {
            return found;
        }
    }
    return nil;
}

static UIWindow *MDReynardWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.windowLevel > UIWindowLevelNormal) {
                continue;
            }
            if (MDFindBrowserViewController(window.rootViewController)) {
                return window;
            }
        }
    }
    return nil;
}

static UIWindow *MDOverlayWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.windowLevel <= UIWindowLevelNormal) {
                continue;
            }
            if ([MDClassName(window.rootViewController) containsString:@"MDRootController"]) {
                return window;
            }
        }
    }
    return nil;
}

static void MDShowHUD(NSString *text) {
    if (text.length == 0) {
        return;
    }
    gMDHudGeneration += 1;
    NSInteger generation = gMDHudGeneration;

    UIWindow *overlay = MDOverlayWindow();
    UIView *host = overlay.rootViewController.view;
    if (!host) {
        return;
    }

    static UILabel *hudLabel = nil;
    if (!hudLabel) {
        hudLabel = [[UILabel alloc] init];
        hudLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        hudLabel.textColor = [UIColor whiteColor];
        hudLabel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.90];
        hudLabel.textAlignment = NSTextAlignmentCenter;
        hudLabel.layer.cornerRadius = 16.0;
        hudLabel.layer.masksToBounds = YES;
        hudLabel.layer.borderWidth = 0.5;
        hudLabel.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
        hudLabel.alpha = 0.0;
        hudLabel.userInteractionEnabled = NO;
        hudLabel.accessibilityLabel = @"快捷手势提示";
        hudLabel.tag = 0x4D44;
        [host addSubview:hudLabel];
    }
    [host bringSubviewToFront:hudLabel];

    hudLabel.text = [NSString stringWithFormat:@"  %@  ", text];
    [hudLabel sizeToFit];
    CGSize fitted = hudLabel.bounds.size;
    CGFloat width = MIN(MAX(fitted.width, 96.0), host.bounds.size.width - 32.0);
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = host.safeAreaInsets;
    }
    hudLabel.frame = CGRectMake(round((host.bounds.size.width - width) / 2.0),
                                safe.top + 96.0,
                                width,
                                34.0);
    [hudLabel.layer removeAllAnimations];
    hudLabel.alpha = 1.0;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.95 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != gMDHudGeneration) {
            return;
        }
        [UIView animateWithDuration:0.3 animations:^{
            hudLabel.alpha = 0.0;
        }];
    });
}

void MDShowToast(NSString *text) {
    MDShowHUD(text);
}

static void MDPerformNavigation(MDNavAction action) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDPerformNavigation(action);
        });
        return;
    }

    UIWindow *window = MDReynardWindow();
    UIViewController *vc = MDFindBrowserViewController(window.rootViewController);
    if (!vc) {
        return;
    }
    // Do not navigate behind our account drawer or a system alert.
    if (vc.presentedViewController) {
        return;
    }

    NSString *command = nil;
    NSString *toast = nil;
    switch (action) {
        case MDNavReload:
            command = @"reload";
            toast = @"已刷新";
            break;
        case MDNavForward:
            command = @"forward";
            toast = @"前进";
            break;
        case MDNavBack:
            command = @"back";
            toast = @"后退";
            break;
    }
    // The injected page script polls the local command endpoint and performs
    // location.reload() / history.forward() / history.back(). Avoids touching
    // Reynard's hidden toolbar state, which the key-command handlers expand.
    MDQueueNavigationCommand(command);

    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback prepare];
    [feedback impactOccurred];
    MDShowHUD(toast);
}

#pragma mark - Gesture handler

@interface MDNavigationGestureHandler : NSObject <UIGestureRecognizerDelegate>
@end

@implementation MDNavigationGestureHandler

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    return !gMDKeyboardVisible;
}

- (void)handleReload:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateEnded) {
        MDPerformNavigation(MDNavReload);
    }
}

- (void)handleForward:(UISwipeGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateEnded) {
        MDPerformNavigation(MDNavForward);
    }
}

- (void)handleBack:(UISwipeGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateEnded) {
        MDPerformNavigation(MDNavBack);
    }
}

@end

#pragma mark - Install

static void MDAttachGestures(UIWindow *window) {
    if (!window || gMDGestureWindow == window) {
        return;
    }
    gMDGestureWindow = window;
    id handler = gMDGestureHandler;
    MDNavigationGestureHandler *delegate = (MDNavigationGestureHandler *)handler;

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:handler
                                                                          action:@selector(handleReload:)];
    tap.numberOfTapsRequired = 1;
    tap.numberOfTouchesRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = delegate;
    [window addGestureRecognizer:tap];

    UISwipeGestureRecognizer *forward = [[UISwipeGestureRecognizer alloc] initWithTarget:handler
                                                                                 action:@selector(handleForward:)];
    forward.direction = UISwipeGestureRecognizerDirectionRight;
    forward.numberOfTouchesRequired = 2;
    forward.cancelsTouchesInView = NO;
    forward.delegate = delegate;
    [window addGestureRecognizer:forward];

    UISwipeGestureRecognizer *back = [[UISwipeGestureRecognizer alloc] initWithTarget:handler
                                                                               action:@selector(handleBack:)];
    back.direction = UISwipeGestureRecognizerDirectionLeft;
    back.numberOfTouchesRequired = 2;
    back.cancelsTouchesInView = NO;
    back.delegate = delegate;
    [window addGestureRecognizer:back];
}

void MDInstallNavigationGestures(void) {
    static BOOL installed = NO;
    if (installed) {
        return;
    }
    installed = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        gMDGestureHandler = [[MDNavigationGestureHandler alloc] init];

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserverForName:UIKeyboardWillShowNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            gMDKeyboardVisible = YES;
        }];
        [center addObserverForName:UIKeyboardWillHideNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            gMDKeyboardVisible = NO;
        }];

        UIWindow *window = MDReynardWindow();
        if (window) {
            MDAttachGestures(window);
        }

        gMDGestureTimer = [NSTimer timerWithTimeInterval:0.5
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
            UIWindow *current = MDReynardWindow();
            if (current) {
                MDAttachGestures(current);
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:gMDGestureTimer forMode:NSRunLoopCommonModes];
    });
}
