#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import <unistd.h>

// Single-app Muse multi-account support for Reynard (Gecko) on iOS 14+.
//
// Each account ("slot") gets its own Gecko profile root through MOZ_APP_DATA /
// MOZ_LOCAL_APP_DATA, plus its own Reynard AppData directory (tabs/history).
// The active slot is chosen in the in-app account switcher and takes effect
// after the app is relaunched.

static NSString * const kMDDomain = @"com.haha1314521.musedock";
static NSString * const kMDActiveSlotKey = @"musedock.activeSlot";
static const NSInteger kMDSlotCount = 10;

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
- (NSString *)slotRootPath:(NSInteger)slot;
- (NSString *)nameForSlot:(NSInteger)slot;
- (NSString *)noteForSlot:(NSInteger)slot;
- (void)setName:(NSString *)name forSlot:(NSInteger)slot;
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

- (NSInteger)activeSlot {
    NSInteger slot = [[NSUserDefaults standardUserDefaults] integerForKey:kMDActiveSlotKey];
    return MDClampSlot(slot);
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
    NSString *key = [NSString stringWithFormat:@"musedock.name.%ld", (long)slot];
    NSString *name = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    if (name.length == 0) {
        return [NSString stringWithFormat:@"Muse 账号 %ld", (long)slot];
    }
    return name;
}

- (NSString *)noteForSlot:(NSInteger)slot {
    NSString *key = [NSString stringWithFormat:@"musedock.note.%ld", (long)slot];
    NSString *note = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    return note ?: @"";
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

@end

static BOOL MDEnsureDirectory(NSString *path) {
    return [[NSFileManager defaultManager] createDirectoryAtPath:path
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil];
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
    MDEnsureDirectory(dataDir);
    MDEnsureDirectory(localDir);
    MDEnsureDirectory(slotAppData);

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
}

#pragma mark - Overlay window

@interface MDPassThroughView : UIView
@end

@implementation MDPassThroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

@end

@interface MDOverlayWindow : UIWindow
@end

@implementation MDOverlayWindow
@end

@interface MDAccountCell : UITableViewCell
@end

@implementation MDAccountCell
@end

@class MDRootController;

@interface MDAccountListController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@end

@implementation MDAccountListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Muse 账号";
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.13 alpha:1.0];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                           target:self
                                                                                           action:@selector(close)];

    UITableView *tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tableView.dataSource = self;
    tableView.delegate = self;
    tableView.backgroundColor = self.view.backgroundColor;
    tableView.separatorColor = [UIColor colorWithWhite:1 alpha:0.10];
    self.tableView = tableView;
    [self.view addSubview:tableView];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return kMDSlotCount;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString * const reuse = @"MDAccountCell";
    MDAccountCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[MDAccountCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    }
    MDStore *store = [MDStore shared];
    NSInteger slot = indexPath.row + 1;
    NSInteger active = store.activeSlot;
    cell.textLabel.text = [store nameForSlot:slot];
    NSString *note = [store noteForSlot:slot];
    if (note.length > 0) {
        cell.detailTextLabel.text = note;
    } else if (slot == active) {
        cell.detailTextLabel.text = @"当前账号";
    } else {
        cell.detailTextLabel.text = @"独立 Gecko 登录环境";
    }
    cell.accessoryType = (slot == active) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    cell.backgroundColor = [UIColor colorWithWhite:1 alpha:0.06];
    cell.tintColor = [UIColor colorWithRed:0.42 green:0.58 blue:0.98 alpha:1.0];
    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"每个账号使用独立的 Gecko 数据目录，Cookie / 登录态互不相通。左滑可重命名账号。切换账号后应用会退出，重新点桌面图标打开即进入所选账号。";
}

- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    if ([view isKindOfClass:[UITableViewHeaderFooterView class]]) {
        UITableViewHeaderFooterView *footer = (UITableViewHeaderFooterView *)view;
        footer.textLabel.textColor = [UIColor colorWithWhite:1 alpha:0.45];
        footer.textLabel.font = [UIFont systemFontOfSize:12];
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger slot = indexPath.row + 1;
    MDStore *store = [MDStore shared];
    if (slot == store.activeSlot) {
        [self close];
        return;
    }

    NSString *name = [store nameForSlot:slot];
    NSString *title = [NSString stringWithFormat:@"切换到「%@」？", name];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"切换后应用会退出，重新点桌面 Muse 图标打开即进入该账号。各账号的登录状态与数据互相独立。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出并切换" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [store setActiveSlot:slot];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSInteger slot = indexPath.row + 1;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *rename = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                         title:@"重命名"
                                                                       handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        completionHandler(YES);
        [weakSelf promptRenameForSlot:slot];
    }];
    rename.backgroundColor = [UIColor colorWithWhite:0.25 alpha:1.0];
    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:@[rename]];
    config.performsFirstActionWithFullSwipe = NO;
    return config;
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
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UITextField *field = alert.textFields.firstObject;
        NSString *name = [field.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [store setName:name forSlot:slot];
        [weakSelf.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

static UIViewController *MDTopPresenter(void);

@interface MDRootController : UIViewController
@property (nonatomic, strong) UIButton *pillButton;
@property (nonatomic, assign) CGPoint panStartCenter;
@end

@implementation MDRootController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view = [[MDPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(0, 0, 86, 36);
    button.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.88];
    button.layer.cornerRadius = 18;
    button.layer.borderWidth = 0.5;
    button.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.28].CGColor;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [button setTitle:[NSString stringWithFormat:@"账号 %ld", (long)[MDStore shared].activeSlot] forState:UIControlStateNormal];
    button.accessibilityLabel = @"切换 Muse 账号";
    [button addTarget:self action:@selector(openAccounts) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [button addGestureRecognizer:pan];
    self.pillButton = button;
    [self.view addSubview:button];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self restorePillPosition];
}

- (void)restorePillPosition {
    UIButton *button = self.pillButton;
    if (!button) {
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGFloat x = [defaults floatForKey:@"musedock.fabX"];
    CGFloat y = [defaults floatForKey:@"musedock.fabY"];
    CGPoint center;
    if (x > 0 && y > 0) {
        center = CGPointMake(x, y);
    } else {
        UIEdgeInsets inset = UIEdgeInsetsZero;
        if (@available(iOS 11.0, *)) {
            inset = self.view.safeAreaInsets;
        }
        center = CGPointMake(self.view.bounds.size.width - inset.right - 16 - button.bounds.size.width / 2.0,
                             inset.top + 54 + button.bounds.size.height / 2.0);
    }
    button.center = [self clampedPillCenter:center];
}

- (CGPoint)clampedPillCenter:(CGPoint)center {
    UIButton *button = self.pillButton;
    CGSize size = button.bounds.size;
    CGFloat halfW = size.width / 2.0;
    CGFloat halfH = size.height / 2.0;
    UIEdgeInsets inset = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        inset = self.view.safeAreaInsets;
    }
    CGFloat minX = inset.left + halfW + 4;
    CGFloat maxX = self.view.bounds.size.width - inset.right - halfW - 4;
    CGFloat minY = inset.top + halfH + 4;
    CGFloat maxY = self.view.bounds.size.height - inset.bottom - halfH - 4;
    if (maxX < minX) maxX = minX;
    if (maxY < minY) maxY = minY;
    center.x = MIN(MAX(center.x, minX), maxX);
    center.y = MIN(MAX(center.y, minY), maxY);
    return center;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIButton *button = self.pillButton;
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.panStartCenter = button.center;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [pan translationInView:self.view];
        CGPoint center = CGPointMake(self.panStartCenter.x + translation.x, self.panStartCenter.y + translation.y);
        button.center = [self clampedPillCenter:center];
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setFloat:button.center.x forKey:@"musedock.fabX"];
        [defaults setFloat:button.center.y forKey:@"musedock.fabY"];
        [defaults synchronize];
    }
}

- (void)openAccounts {
    UIViewController *presenter = MDTopPresenter();
    if (!presenter || presenter.presentedViewController) {
        return;
    }
    MDAccountListController *list = [[MDAccountListController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:list];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 13.0, *)) {
        UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
        [appearance configureWithOpaqueBackground];
        appearance.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.15 alpha:1.0];
        appearance.titleTextAttributes = @{NSForegroundColorAttributeName: [UIColor whiteColor]};
        nav.navigationBar.standardAppearance = appearance;
        nav.navigationBar.scrollEdgeAppearance = appearance;
        nav.navigationBar.tintColor = [UIColor whiteColor];
    }
    [presenter presentViewController:nav animated:YES completion:nil];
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

static void MDInstallOverlay(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallOverlay();
        });
        return;
    }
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
    gMDRootController = [[MDRootController alloc] init];
    gMDOverlayWindow.rootViewController = gMDRootController;
    gMDOverlayWindow.hidden = NO;
}

__attribute__((constructor))
static void MDInit(void) {
    @autoreleasepool {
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
