#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import <unistd.h>
#import <math.h>
#import "muse_proxy.h"
#import "muse_usage.h"
#import "muse_fullscreen.h"

// Single-app Muse multi-account support for Reynard (Gecko) on iOS 14+.
//
// Each account ("slot") gets its own Gecko profile root through MOZ_APP_DATA /
// MOZ_LOCAL_APP_DATA, plus its own Reynard AppData directory (tabs/history).
// The active slot is chosen in the in-app account drawer and takes effect
// after the app is relaunched.

static NSString * const kMDActiveSlotKey = @"musedock.activeSlot";
static const NSInteger kMDSlotCount = 10;

// Palette aligned with MuseLauncher (dark).
static UIColor *MDColorHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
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

    MDProxyPrepareForSlot(slotRoot);
    MDUsageStart(slot);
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
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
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
            exit(0);
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

@end

#pragma mark - Root overlay

static UIViewController *MDTopPresenter(void);

@interface MDRootController : UIViewController
@property (nonatomic, strong) UIButton *pillButton;
@property (nonatomic, strong) UILabel *pillAvatarLabel;
@property (nonatomic, assign) CGPoint panStartCenter;
@end

@implementation MDRootController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view = [[MDPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = [UIColor clearColor];
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    MDStore *store = [MDStore shared];
    NSInteger slot = store.activeSlot;
    NSString *name = [store nameForSlot:slot];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(0, 0, 112, 42);
    button.backgroundColor = MDColorHex(MD_FAB_BG, 0.94);
    button.layer.cornerRadius = 14.0;
    button.layer.borderWidth = 0.8;
    button.layer.borderColor = MDColorHex(MD_BLUE, 0.45).CGColor;
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [button setTitleColor:MDColorHex(MD_TEXT_PRIMARY, 1.0) forState:UIControlStateNormal];
    [button setTitle:[NSString stringWithFormat:@"账号 %ld", (long)slot] forState:UIControlStateNormal];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 46.0, 0, 8.0);
    button.accessibilityLabel = @"切换 Muse 账号";
    [button addTarget:self action:@selector(openAccounts) forControlEvents:UIControlEventTouchUpInside];

    UILabel *avatar = [[UILabel alloc] initWithFrame:CGRectMake(7.0, 7.0, 28.0, 28.0)];
    avatar.backgroundColor = MDColorHex(MD_TILE_BG, 1.0);
    avatar.layer.cornerRadius = 8.0;
    avatar.layer.masksToBounds = YES;
    avatar.textAlignment = NSTextAlignmentCenter;
    avatar.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    avatar.textColor = MDColorHex(MD_BLUE, 1.0);
    avatar.text = [store glyphForSlot:slot name:name];
    avatar.userInteractionEnabled = NO;
    [button addSubview:avatar];
    self.pillAvatarLabel = avatar;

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
        center = CGPointMake(self.view.bounds.size.width - inset.right - 12.0 - button.bounds.size.width / 2.0,
                             inset.top + 56.0 + button.bounds.size.height / 2.0);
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
    CGFloat minX = inset.left + halfW + 4.0;
    CGFloat maxX = self.view.bounds.size.width - inset.right - halfW - 4.0;
    CGFloat minY = inset.top + halfH + 4.0;
    CGFloat maxY = self.view.bounds.size.height - inset.bottom - halfH - 4.0;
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
    MDAccountDrawerController *drawer = [[MDAccountDrawerController alloc] init];
    drawer.modalPresentationStyle = UIModalPresentationOverFullScreen;
    drawer.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [presenter presentViewController:drawer animated:NO completion:nil];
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

static BOOL gMDBootstrapURLLaunched = NO;

// v2.4 and earlier started on a blank tab (Reynard's initial tab ignores the
// custom new-tab URL), which looked like a black screen once the toolbars were
// hidden. Open Muse through Reynard's own reynard://?url= handler on the first
// launch of each account so a fresh account lands on Muse / its login page.
static void MDScheduleInitialURL(void) {
    if (gMDBootstrapURLLaunched) {
        return;
    }
    NSInteger slot = [MDStore shared].activeSlot;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *key = [NSString stringWithFormat:@"musedock.bootstrapURL.%ld", (long)slot];
    if ([defaults boolForKey:key]) {
        return;
    }
    gMDBootstrapURLLaunched = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSURL *url = [NSURL URLWithString:@"reynard://?url=https%3A%2F%2Fmuse.ai%2F"];
        if (!url) {
            gMDBootstrapURLLaunched = NO;
            return;
        }
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
            if (success) {
                NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
                [d setBool:YES forKey:key];
                [d synchronize];
            } else {
                gMDBootstrapURLLaunched = NO;
            }
        }];
    });
}

static void MDInstallOverlay(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MDInstallOverlay();
        });
        return;
    }
    MDScheduleInitialURL();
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
    MDInstallFullscreenChromeHider();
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
