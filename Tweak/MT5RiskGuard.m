//
// MT5RiskGuard.m
// Pure Objective-C runtime tweak for MetaTrader 5 iOS (LiveContainer compatible)
// Zero external hooking dependencies (no CydiaSubstrate / ElleKit required).
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Constants & UserDefaults Keys

static NSString *const kRGPrefix                  = @"MT5RG_";
static NSString *const kRGEnabled                 = @"MT5RG_Enabled";
static NSString *const kRGUsePercent              = @"MT5RG_UsePercent";
static NSString *const kRGMaxDailyLoss            = @"MT5RG_MaxDailyLoss";          // USD or %
static NSString *const kRGDailyProfitTarget       = @"MT5RG_DailyProfitTarget";     // USD or %
static NSString *const kRGLockOnProfitTarget      = @"MT5RG_LockOnProfitTarget";
static NSString *const kRGMaxTradesPerDay         = @"MT5RG_MaxTradesPerDay";       // 0 = unlimited
static NSString *const kRGRevengeCooldownMin      = @"MT5RG_RevengeCooldownMin";    // 0 = disabled
static NSString *const kRGPreTradeCheck           = @"MT5RG_PreTradeCheck";
static NSString *const kRGSettingsLockedDate      = @"MT5RG_SettingsLockedDate";

// Daily runtime state
static NSString *const kRGActiveDate              = @"MT5RG_ActiveDate";
static NSString *const kRGStartBalance            = @"MT5RG_StartBalance";
static NSString *const kRGLastKnownBalance        = @"MT5RG_LastKnownBalance";
static NSString *const kRGTradesToday             = @"MT5RG_TradesToday";
static NSString *const kRGSoftWarningShown        = @"MT5RG_SoftWarningShown";
static NSString *const kRGCooldownUntil           = @"MT5RG_CooldownUntil";
static NSString *const kRGOverrideUntil           = @"MT5RG_OverrideUntil";

#pragma mark - Helper Functions

static NSString *RGTodayString(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd";
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    return [fmt stringFromDate:[NSDate date]];
}

static BOOL RGParseNumber(NSString *raw, double *outVal) {
    if (!raw || raw.length == 0) return NO;
    // Strip spaces, non-breaking spaces, currency symbols, keep digits, '.', '-', ','
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= '0' && c <= '9') || c == '.' || c == '-' || c == ',') {
            [clean appendFormat:@"%C", c];
        } else if (c == 0x2212) { // Unicode minus sign
            [clean appendString:@"-"];
        }
    }
    if (clean.length == 0) return NO;

    // Handle comma decimal vs thousand separator:
    // If both ',' and '.' exist -> remove ',' (thousand separator).
    // If only ',' exists and has <= 2 digits after last ',' -> replace ',' with '.'.
    BOOL hasDot = [clean containsString:@"."];
    BOOL hasComma = [clean containsString:@","];
    if (hasDot && hasComma) {
        [clean replaceOccurrencesOfString:@"," withString:@"" options:0 range:NSMakeRange(0, clean.length)];
    } else if (hasComma) {
        NSRange lastComma = [clean rangeOfString:@"," options:NSBackwardsSearch];
        NSUInteger digitsAfter = clean.length - (lastComma.location + 1);
        if (digitsAfter == 2 || digitsAfter == 1) {
            [clean replaceOccurrencesOfString:@"," withString:@"." options:0 range:NSMakeRange(0, clean.length)];
        } else {
            [clean replaceOccurrencesOfString:@"," withString:@"" options:0 range:NSMakeRange(0, clean.length)];
        }
    }

    NSScanner *scanner = [NSScanner scannerWithString:clean];
    double val = 0.0;
    if ([scanner scanDouble:&val] && !isnan(val) && !isinf(val)) {
        if (outVal) *outVal = val;
        return YES;
    }
    return NO;
}

static UIWindow *RGKeyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive &&
                [scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow && !w.hidden) return w;
                }
                if (ws.windows.firstObject) return ws.windows.firstObject;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
}

static UIViewController *RGTopViewController(void) {
    UIWindow *win = RGKeyWindow();
    UIViewController *vc = win.rootViewController;
    while (vc) {
        if (vc.presentedViewController) {
            vc = vc.presentedViewController;
        } else if ([vc isKindOfClass:[UINavigationController class]]) {
            vc = ((UINavigationController *)vc).visibleViewController;
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            vc = ((UITabBarController *)vc).selectedViewController;
        } else {
            break;
        }
    }
    return vc;
}

#pragma mark - Risk Guard Manager

typedef NS_ENUM(NSInteger, RGLockReason) {
    RGLockReasonNone = 0,
    RGLockReasonMaxDailyLoss,
    RGLockReasonDailyProfitTarget,
    RGLockReasonRevengeCooldown,
    RGLockReasonMaxTrades
};

@interface MT5RiskGuardManager : NSObject

+ (instancetype)shared;

// Settings
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL usePercent;
@property (nonatomic, assign) double maxDailyLoss;
@property (nonatomic, assign) double dailyProfitTarget;
@property (nonatomic, assign) BOOL lockOnProfitTarget;
@property (nonatomic, assign) NSInteger maxTradesPerDay;
@property (nonatomic, assign) NSInteger revengeCooldownMinutes;
@property (nonatomic, assign) BOOL preTradeCheckEnabled;

// Live values
@property (nonatomic, assign) BOOL hasAccountData;
@property (nonatomic, assign) double currentBalance;
@property (nonatomic, assign) double currentEquity;
@property (nonatomic, assign) double startBalanceToday;
@property (nonatomic, assign) NSInteger tradesToday;

// HUD
@property (nonatomic, strong) UIView *hudView;
@property (nonatomic, strong) UILabel *hudLabel;
@property (nonatomic, strong) NSTimer *hudTimer;

- (void)installHUDIfNeeded;
- (void)beginSummaryUpdate;
- (void)ingestSummaryRowTitle:(NSString *)title value:(NSString *)value index:(NSUInteger)index;
- (void)endSummaryUpdate;

- (double)dailyPnL;
- (double)effectiveMaxLossUSD;
- (double)effectiveProfitTargetUSD;
- (RGLockReason)currentLockReason;
- (NSTimeInterval)remainingCooldownSeconds;
- (BOOL)isOverrideActive;
- (BOOL)isSettingsLockedToday;

- (void)recordNewTradeAttempt;
- (void)syncStartBalanceToCurrent;

/// Evaluates whether a new trade action is allowed.
/// If allowed (or after user confirms Pre-Trade Check), executes `proceedBlock`.
- (void)guardNewTradeWithContext:(NSString *)context proceed:(void (^)(void))proceedBlock;
- (void)showLockAlertForReason:(RGLockReason)reason;
- (void)presentDashboard;

@end

@implementation MT5RiskGuardManager {
    BOOL _sawBalanceInBatch;
    BOOL _sawEquityInBatch;
    double _batchBalance;
    double _batchEquity;
    NSUInteger _batchRowIndex;
    BOOL _alertShowing;
}

+ (instancetype)shared {
    static MT5RiskGuardManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MT5RiskGuardManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self registerDefaults];
        [self loadState];
        [self checkDailyReset];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (void)registerDefaults {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud registerDefaults:@{
        kRGEnabled: @YES,
        kRGUsePercent: @NO,
        kRGMaxDailyLoss: @(50.0),
        kRGDailyProfitTarget: @(100.0),
        kRGLockOnProfitTarget: @YES,
        kRGMaxTradesPerDay: @(5),
        kRGRevengeCooldownMin: @(10),
        kRGPreTradeCheck: @YES,
        kRGTradesToday: @(0),
        kRGSoftWarningShown: @NO,
    }];
}

- (void)loadState {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    self.enabled = [ud boolForKey:kRGEnabled];
    self.usePercent = [ud boolForKey:kRGUsePercent];
    self.maxDailyLoss = [ud doubleForKey:kRGMaxDailyLoss];
    self.dailyProfitTarget = [ud doubleForKey:kRGDailyProfitTarget];
    self.lockOnProfitTarget = [ud boolForKey:kRGLockOnProfitTarget];
    self.maxTradesPerDay = [ud integerForKey:kRGMaxTradesPerDay];
    self.revengeCooldownMinutes = [ud integerForKey:kRGRevengeCooldownMin];
    self.preTradeCheckEnabled = [ud boolForKey:kRGPreTradeCheck];

    self.startBalanceToday = [ud doubleForKey:kRGStartBalance];
    self.tradesToday = [ud integerForKey:kRGTradesToday];
}

- (void)saveSettings {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:self.enabled forKey:kRGEnabled];
    [ud setBool:self.usePercent forKey:kRGUsePercent];
    [ud setDouble:self.maxDailyLoss forKey:kRGMaxDailyLoss];
    [ud setDouble:self.dailyProfitTarget forKey:kRGDailyProfitTarget];
    [ud setBool:self.lockOnProfitTarget forKey:kRGLockOnProfitTarget];
    [ud setInteger:self.maxTradesPerDay forKey:kRGMaxTradesPerDay];
    [ud setInteger:self.revengeCooldownMinutes forKey:kRGRevengeCooldownMin];
    [ud setBool:self.preTradeCheckEnabled forKey:kRGPreTradeCheck];
    [ud synchronize];
    [self refreshHUD];
}

- (void)checkDailyReset {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *today = RGTodayString();
    NSString *savedDate = [ud stringForKey:kRGActiveDate];
    if (![savedDate isEqualToString:today]) {
        [ud setObject:today forKey:kRGActiveDate];
        [ud setDouble:0.0 forKey:kRGStartBalance];
        [ud setDouble:0.0 forKey:kRGLastKnownBalance];
        [ud setInteger:0 forKey:kRGTradesToday];
        [ud setBool:NO forKey:kRGSoftWarningShown];
        [ud setDouble:0.0 forKey:kRGCooldownUntil];
        [ud setDouble:0.0 forKey:kRGOverrideUntil];
        [ud synchronize];

        self.startBalanceToday = 0.0;
        self.tradesToday = 0;
    }
}

- (void)onAppDidBecomeActive {
    [self checkDailyReset];
    [self installHUDIfNeeded];
    [self refreshHUD];
}

#pragma mark - RowBoard Ingestion

- (void)beginSummaryUpdate {
    _sawBalanceInBatch = NO;
    _sawEquityInBatch = NO;
    _batchBalance = 0.0;
    _batchEquity = 0.0;
    _batchRowIndex = 0;
}

- (void)ingestSummaryRowTitle:(NSString *)title value:(NSString *)value index:(NSUInteger)index {
    if (!title || !value) return;
    NSString *lower = title.lowercaseString;
    double parsed = 0.0;
    if (!RGParseNumber(value, &parsed)) return;

    // Match common localizations (English, Indonesian, Russian, etc.)
    if ([lower containsString:@"balance"] || [lower containsString:@"saldo"] || [lower containsString:@"баланс"]) {
        _sawBalanceInBatch = YES;
        _batchBalance = parsed;
    } else if ([lower containsString:@"equity"] || [lower containsString:@"ekuitas"] || [lower containsString:@"средства"]) {
        _sawEquityInBatch = YES;
        _batchEquity = parsed;
    } else if (index == 0 && !_sawBalanceInBatch) {
        // Fallback: Row 0 on MT5 Trade summary is Balance
        _sawBalanceInBatch = YES;
        _batchBalance = parsed;
    } else if (index == 1 && !_sawEquityInBatch) {
        // Fallback: Row 1 on MT5 Trade summary is Equity
        _sawEquityInBatch = YES;
        _batchEquity = parsed;
    }
    _batchRowIndex++;
}

- (void)endSummaryUpdate {
    if (!_sawBalanceInBatch && !_sawEquityInBatch) return;

    [self checkDailyReset];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    double prevBalance = [ud doubleForKey:kRGLastKnownBalance];

    if (_sawBalanceInBatch && _batchBalance > 0.0) {
        self.currentBalance = _batchBalance;
        if (!_sawEquityInBatch) {
            self.currentEquity = _batchBalance;
        }
        // Set Starting Balance once per day
        if (self.startBalanceToday <= 0.0) {
            self.startBalanceToday = _batchBalance;
            [ud setDouble:_batchBalance forKey:kRGStartBalance];
        }
        // Detect closed losing trade (balance dropped noticeably) -> Anti-Revenge Cooldown
        if (prevBalance > 0.0 && (_batchBalance < prevBalance - 0.50)) {
            if (self.enabled && self.revengeCooldownMinutes > 0 && ![self isOverrideActive]) {
                NSTimeInterval until = [[NSDate date] timeIntervalSince1970] + (self.revengeCooldownMinutes * 60.0);
                NSTimeInterval existing = [ud doubleForKey:kRGCooldownUntil];
                if (until > existing) {
                    [ud setDouble:until forKey:kRGCooldownUntil];
                    [self showToastBanner:[NSString stringWithFormat:@"Loss terdeteksi (-%.2f). Cooldown %ld menit aktif — tarik napas dulu.",
                                           (prevBalance - _batchBalance), (long)self.revengeCooldownMinutes]
                                    color:[UIColor systemOrangeColor]];
                }
            }
        }
        [ud setDouble:_batchBalance forKey:kRGLastKnownBalance];
        [ud synchronize];
    }

    if (_sawEquityInBatch) {
        self.currentEquity = _batchEquity;
    }

    if (self.currentBalance > 0.0 || self.currentEquity > 0.0) {
        self.hasAccountData = YES;
    }

    [self evaluateSoftWarning];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self installHUDIfNeeded];
        [self refreshHUD];
    });
}

#pragma mark - Calculations

- (double)dailyPnL {
    if (!self.hasAccountData || self.startBalanceToday <= 0.0) return 0.0;
    return self.currentEquity - self.startBalanceToday;
}

- (double)effectiveMaxLossUSD {
    if (self.maxDailyLoss <= 0.0) return 0.0;
    if (self.usePercent && self.startBalanceToday > 0.0) {
        return self.startBalanceToday * (self.maxDailyLoss / 100.0);
    }
    return self.maxDailyLoss;
}

- (double)effectiveProfitTargetUSD {
    if (self.dailyProfitTarget <= 0.0) return 0.0;
    if (self.usePercent && self.startBalanceToday > 0.0) {
        return self.startBalanceToday * (self.dailyProfitTarget / 100.0);
    }
    return self.dailyProfitTarget;
}

- (NSTimeInterval)remainingCooldownSeconds {
    double until = [[NSUserDefaults standardUserDefaults] doubleForKey:kRGCooldownUntil];
    double rem = until - [[NSDate date] timeIntervalSince1970];
    return rem > 0 ? rem : 0;
}

- (BOOL)isOverrideActive {
    double until = [[NSUserDefaults standardUserDefaults] doubleForKey:kRGOverrideUntil];
    return until > [[NSDate date] timeIntervalSince1970];
}

- (BOOL)isSettingsLockedToday {
    NSString *lockedDate = [[NSUserDefaults standardUserDefaults] stringForKey:kRGSettingsLockedDate];
    return [lockedDate isEqualToString:RGTodayString()];
}

- (RGLockReason)currentLockReason {
    if (!self.enabled) return RGLockReasonNone;
    if ([self isOverrideActive]) return RGLockReasonNone;

    double pnl = [self dailyPnL];
    double maxLoss = [self effectiveMaxLossUSD];
    double targetProfit = [self effectiveProfitTargetUSD];

    if (self.hasAccountData && maxLoss > 0.0 && pnl <= -maxLoss) {
        return RGLockReasonMaxDailyLoss;
    }
    if (self.hasAccountData && self.lockOnProfitTarget && targetProfit > 0.0 && pnl >= targetProfit) {
        return RGLockReasonDailyProfitTarget;
    }
    if ([self remainingCooldownSeconds] > 0) {
        return RGLockReasonRevengeCooldown;
    }
    if (self.maxTradesPerDay > 0 && self.tradesToday >= self.maxTradesPerDay) {
        return RGLockReasonMaxTrades;
    }
    return RGLockReasonNone;
}

- (void)evaluateSoftWarning {
    if (!self.enabled || !self.hasAccountData) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud boolForKey:kRGSoftWarningShown]) return;

    double pnl = [self dailyPnL];
    double maxLoss = [self effectiveMaxLossUSD];
    if (maxLoss > 0.0 && pnl <= -(maxLoss * 0.70) && pnl > -maxLoss) {
        [ud setBool:YES forKey:kRGSoftWarningShown];
        [ud synchronize];
        [self showToastBanner:[NSString stringWithFormat:@"PERINGATAN: Daily loss sudah %.0f%% dari batas harian! Hati-hati overtrade.",
                               (fabs(pnl) / maxLoss) * 100.0]
                        color:[UIColor systemYellowColor]];
    }
}

- (void)recordNewTradeAttempt {
    [self checkDailyReset];
    self.tradesToday += 1;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:self.tradesToday forKey:kRGTradesToday];
    [ud synchronize];
    [self refreshHUD];
}

- (void)syncStartBalanceToCurrent {
    if (self.currentBalance <= 0.0) return;
    self.startBalanceToday = self.currentBalance;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:self.currentBalance forKey:kRGStartBalance];
    [ud setDouble:self.currentBalance forKey:kRGLastKnownBalance];
    [ud setBool:NO forKey:kRGSoftWarningShown];
    [ud synchronize];
    [self refreshHUD];
}

#pragma mark - Floating HUD

- (void)installHUDIfNeeded {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = RGKeyWindow();
        if (!win) return;

        if (!self.hudView) {
            CGFloat topInset = 50.0;
            if (@available(iOS 11.0, *)) {
                topInset = MAX(win.safeAreaInsets.top + 4.0, 44.0);
            }
            UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(12, topInset, 195, 28)];
            pill.layer.cornerRadius = 14.0;
            pill.layer.borderWidth = 1.0;
            pill.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.25] CGColor];
            pill.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.16 alpha:0.88];
            pill.layer.shadowColor = [[UIColor blackColor] CGColor];
            pill.layer.shadowOpacity = 0.35;
            pill.layer.shadowRadius = 4.0;
            pill.layer.shadowOffset = CGSizeMake(0, 2);
            pill.userInteractionEnabled = YES;

            UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectInset(pill.bounds, 10, 2)];
            lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            lbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
            lbl.textColor = [UIColor whiteColor];
            lbl.textAlignment = NSTextAlignmentCenter;
            lbl.text = @"RG: Buka tab Trade";
            [pill addSubview:lbl];

            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onHUDTapped)];
            [pill addGestureRecognizer:tap];

            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onHUDDragged:)];
            [pill addGestureRecognizer:pan];

            self.hudView = pill;
            self.hudLabel = lbl;
        }

        if (self.hudView.superview != win) {
            [win addSubview:self.hudView];
        }
        [win bringSubviewToFront:self.hudView];

        if (!self.hudTimer) {
            self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                             target:self
                                                           selector:@selector(refreshHUD)
                                                           userInfo:nil
                                                            repeats:YES];
        }
        [self refreshHUD];
    });
}

- (void)onHUDTapped {
    [self presentDashboard];
}

- (void)onHUDDragged:(UIPanGestureRecognizer *)pan {
    UIView *v = self.hudView;
    if (!v || !v.superview) return;
    CGPoint delta = [pan translationInView:v.superview];
    CGPoint c = v.center;
    c.x += delta.x;
    c.y += delta.y;

    CGRect bounds = v.superview.bounds;
    CGFloat halfW = v.bounds.size.width / 2.0;
    CGFloat halfH = v.bounds.size.height / 2.0;
    c.x = MAX(halfW + 6, MIN(bounds.size.width - halfW - 6, c.x));
    c.y = MAX(halfH + 24, MIN(bounds.size.height - halfH - 24, c.y));

    v.center = c;
    [pan setTranslation:CGPointZero inView:v.superview];
}

- (void)refreshHUD {
    if (!self.hudView || !self.hudLabel) return;
    if (self.hudView.superview) {
        [self.hudView.superview bringSubviewToFront:self.hudView];
    }

    if (!self.enabled) {
        self.hudLabel.text = @"RG: OFF (Tap)";
        self.hudView.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.75];
        return;
    }

    NSTimeInterval cd = [self remainingCooldownSeconds];
    if (cd > 0 && ![self isOverrideActive]) {
        NSInteger mins = (NSInteger)cd / 60;
        NSInteger secs = (NSInteger)cd % 60;
        self.hudLabel.text = [NSString stringWithFormat:@"COOLDOWN %02ld:%02ld", (long)mins, (long)secs];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.85 green:0.45 blue:0.05 alpha:0.92];
        return;
    }

    if (!self.hasAccountData) {
        self.hudLabel.text = @"RG: Buka tab Trade";
        self.hudView.backgroundColor = [UIColor colorWithRed:0.12 green:0.15 blue:0.20 alpha:0.88];
        return;
    }

    double pnl = [self dailyPnL];
    double maxLoss = [self effectiveMaxLossUSD];
    double targetProfit = [self effectiveProfitTargetUSD];
    NSString *sign = pnl >= 0 ? @"+" : @"-";
    NSString *limitStr = maxLoss > 0 ? [NSString stringWithFormat:@"/ -%.0f", maxLoss] : @"";

    if ([self isOverrideActive]) {
        self.hudLabel.text = [NSString stringWithFormat:@"OVR %@%.2f %@", sign, fabs(pnl), limitStr];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.45 green:0.15 blue:0.55 alpha:0.90];
        return;
    }

    RGLockReason reason = [self currentLockReason];
    if (reason == RGLockReasonMaxDailyLoss) {
        self.hudLabel.text = [NSString stringWithFormat:@"LOCKED %@%.2f %@", sign, fabs(pnl), limitStr];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.78 green:0.12 blue:0.15 alpha:0.95];
    } else if (reason == RGLockReasonDailyProfitTarget) {
        self.hudLabel.text = [NSString stringWithFormat:@"TARGET! +%.2f", pnl];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.08 green:0.55 blue:0.32 alpha:0.95];
    } else if (reason == RGLockReasonMaxTrades) {
        self.hudLabel.text = [NSString stringWithFormat:@"MAX TRADE (%ld/%ld)", (long)self.tradesToday, (long)self.maxTradesPerDay];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.78 green:0.12 blue:0.15 alpha:0.95];
    } else if (maxLoss > 0 && pnl <= -(maxLoss * 0.70)) {
        self.hudLabel.text = [NSString stringWithFormat:@"WARN %@%.2f %@", sign, fabs(pnl), limitStr];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.80 green:0.55 blue:0.05 alpha:0.92];
    } else if (pnl >= 0) {
        NSString *tpStr = targetProfit > 0 ? [NSString stringWithFormat:@"/ +%.0f", targetProfit] : @"";
        self.hudLabel.text = [NSString stringWithFormat:@"Day +%.2f %@", pnl, tpStr];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.08 green:0.42 blue:0.25 alpha:0.88];
    } else {
        self.hudLabel.text = [NSString stringWithFormat:@"Day -%.2f %@", fabs(pnl), limitStr];
        self.hudView.backgroundColor = [UIColor colorWithRed:0.14 green:0.16 blue:0.22 alpha:0.88];
    }
}

#pragma mark - Toast Banner

- (void)showToastBanner:(NSString *)message color:(UIColor *)bgColor {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = RGKeyWindow();
        if (!win) return;

        CGFloat topInset = 50.0;
        if (@available(iOS 11.0, *)) {
            topInset = MAX(win.safeAreaInsets.top + 38.0, 76.0);
        }

        UILabel *banner = [[UILabel alloc] initWithFrame:CGRectMake(16, topInset, win.bounds.size.width - 32, 54)];
        banner.backgroundColor = [bgColor colorWithAlphaComponent:0.95];
        banner.textColor = (bgColor == [UIColor systemYellowColor]) ? [UIColor blackColor] : [UIColor whiteColor];
        banner.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
        banner.textAlignment = NSTextAlignmentCenter;
        banner.numberOfLines = 2;
        banner.text = message;
        banner.layer.cornerRadius = 12.0;
        banner.clipsToBounds = YES;
        banner.alpha = 0.0;
        [win addSubview:banner];

        [UIView animateWithDuration:0.25 animations:^{
            banner.alpha = 1.0;
        } completion:^(BOOL finished) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.3 animations:^{
                    banner.alpha = 0.0;
                } completion:^(BOOL done) {
                    [banner removeFromSuperview];
                }];
            });
        }];
    });
}

#pragma mark - Trade Guard & Friction Alerts

- (void)guardNewTradeWithContext:(NSString *)context proceed:(void (^)(void))proceedBlock {
    if (!self.enabled) {
        if (proceedBlock) proceedBlock();
        return;
    }

    [self checkDailyReset];
    RGLockReason reason = [self currentLockReason];

    if (reason != RGLockReasonNone) {
        [self showLockAlertForReason:reason];
        return;
    }

    if (self.preTradeCheckEnabled) {
        [self showPreTradeCheckWithContext:context proceed:proceedBlock];
    } else {
        if (proceedBlock) proceedBlock();
    }
}

- (void)showLockAlertForReason:(RGLockReason)reason {
    if (_alertShowing) return;
    _alertShowing = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *topVC = RGTopViewController();
        if (!topVC) {
            self->_alertShowing = NO;
            return;
        }

        double pnl = [self dailyPnL];
        NSString *title = @"RISK GUARD AKTIF";
        NSString *msg = @"";

        switch (reason) {
            case RGLockReasonMaxDailyLoss:
                title = @"STOP! MAX DAILY LOSS TERCAPAI";
                msg = [NSString stringWithFormat:
                       @"PnL hari ini: %.2f (Batas: -%.2f).\n\nTutup chart, istirahat dulu. Jangan balas dendam ke market. Reset otomatis besok jam 00:00.\n\n(Menutup posisi yang sedang terbuka tetap diperbolehkan.)",
                       pnl, [self effectiveMaxLossUSD]];
                break;
            case RGLockReasonDailyProfitTarget:
                title = @"TARGET PROFIT HARIAN TERCAPAI!";
                msg = [NSString stringWithFormat:
                       @"PnL hari ini: +%.2f (Target: +%.2f).\n\nAmankan profitmu hari ini. Jangan serakah sampai mengembalikan profit ke market!",
                       pnl, [self effectiveProfitTargetUSD]];
                break;
            case RGLockReasonRevengeCooldown: {
                NSTimeInterval cd = [self remainingCooldownSeconds];
                title = @"COOLDOWN ANTI-REVENGE";
                msg = [NSString stringWithFormat:
                       @"Kamu baru saja mengalami loss. Tunggu %02ld:%02ld lagi sebelum buka posisi baru biar kepala dingin dulu.",
                       (long)((NSInteger)cd / 60), (long)((NSInteger)cd % 60)];
                break;
            }
            case RGLockReasonMaxTrades:
                title = @"BATAS ENTRY HARIAN HABIS";
                msg = [NSString stringWithFormat:
                       @"Kamu sudah melakukan %ld/%ld entry hari ini.\n\nCukup untuk hari ini — hindari overtrading.",
                       (long)self.tradesToday, (long)self.maxTradesPerDay];
                break;
            default:
                break;
        }

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:msg
                                                              preferredStyle:UIAlertControllerStyleAlert];

        [alert addAction:[UIAlertAction actionWithTitle:@"Oke, Saya Istirahat"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction * _Nonnull action) {
            self->_alertShowing = NO;
        }]];

        [alert addAction:[UIAlertAction actionWithTitle:@"Override Darurat (Tunggu 60d)"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction * _Nonnull action) {
            self->_alertShowing = NO;
            [self startOverrideFrictionFlow];
        }]];

        [topVC presentViewController:alert animated:YES completion:nil];
    });
}

- (void)startOverrideFrictionFlow {
    UIViewController *topVC = RGTopViewController();
    if (!topVC) return;

    __block NSInteger secondsLeft = 60;
    UIAlertController *waitAlert = [UIAlertController alertControllerWithTitle:@"Tahan Dulu — 60 Detik"
                                                                       message:@"Tarik napas. Pikirkan lagi: apakah ini sesuai rencana trading atau cuma emosi?\n\nMenunggu 60 detik..."
                                                                preferredStyle:UIAlertControllerStyleAlert];

    [waitAlert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"Ketik: SAYA SADAR";
        tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
    }];

    __block NSTimer *countdownTimer = nil;
    UIAlertAction *confirmAction = [UIAlertAction actionWithTitle:@"Buka Kunci (60d)"
                                                            style:UIAlertActionStyleDestructive
                                                          handler:^(UIAlertAction * _Nonnull action) {
        [countdownTimer invalidate];
        NSString *typed = [[waitAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
        if ([typed isEqualToString:@"SAYA SADAR"]) {
            // Unlock for 15 minutes
            double until = [[NSDate date] timeIntervalSince1970] + (15.0 * 60.0);
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setDouble:until forKey:kRGOverrideUntil];
            [ud synchronize];
            [self refreshHUD];
            [self showToastBanner:@"Override aktif selama 15 menit. Trading dengan sadar!" color:[UIColor systemPurpleColor]];
        } else {
            [self showToastBanner:@"Teks tidak cocok. Kunci tetap aktif." color:[UIColor systemRedColor]];
        }
    }];
    confirmAction.enabled = NO;

    [waitAlert addAction:[UIAlertAction actionWithTitle:@"Batal (Tetap Kunci)"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction * _Nonnull action) {
        [countdownTimer invalidate];
    }]];
    [waitAlert addAction:confirmAction];

    [topVC presentViewController:waitAlert animated:YES completion:^{
        countdownTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
            secondsLeft -= 1;
            if (secondsLeft <= 0) {
                [timer invalidate];
                waitAlert.message = @"Waktu tunggu selesai. Ketik \"SAYA SADAR\" lalu tekan Buka Kunci (aktif 15 menit).";
                confirmAction.enabled = YES;
            } else {
                waitAlert.message = [NSString stringWithFormat:@"Tarik napas. Pikirkan lagi: apakah ini sesuai rencana atau cuma emosi?\n\nMenunggu %ld detik...", (long)secondsLeft];
            }
        }];
    }];
}

- (void)showPreTradeCheckWithContext:(NSString *)context proceed:(void (^)(void))proceedBlock {
    if (_alertShowing) return;
    _alertShowing = YES;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *topVC = RGTopViewController();
        if (!topVC) {
            self->_alertShowing = NO;
            if (proceedBlock) proceedBlock();
            return;
        }

        double pnl = [self dailyPnL];
        double maxLoss = [self effectiveMaxLossUSD];
        NSString *summary = self.hasAccountData
            ? [NSString stringWithFormat:@"PnL Hari Ini: %@%.2f | Limit: -%.2f | Entry: %ld/%ld\n\n",
               pnl >= 0 ? @"+" : @"-", fabs(pnl), maxLoss,
               (long)self.tradesToday, (long)self.maxTradesPerDay]
            : @"";

        NSString *msg = [NSString stringWithFormat:
                         @"%@Cek cepat sebelum entry:\n• Lot sudah sesuai risk?\n• Sudah tahu posisi SL?\n• Yakin ini setup valid, bukan emosi?",
                         summary];

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cek Disiplin Trading"
                                                                     message:msg
                                                              preferredStyle:UIAlertControllerStyleAlert];

        [alert addAction:[UIAlertAction actionWithTitle:@"Batal (Tahan Dulu)"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction * _Nonnull action) {
            self->_alertShowing = NO;
        }]];

        [alert addAction:[UIAlertAction actionWithTitle:@"Ya, Saya Sadar — Lanjut"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            self->_alertShowing = NO;
            if (proceedBlock) proceedBlock();
        }]];

        [topVC presentViewController:alert animated:YES completion:nil];
    });
}

#pragma mark - Settings & Dashboard Menu

- (void)presentDashboard {
    UIViewController *topVC = RGTopViewController();
    if (!topVC) return;

    double pnl = [self dailyPnL];
    NSString *unit = self.usePercent ? @"%" : @"$";
    NSString *statusLine = self.hasAccountData
        ? [NSString stringWithFormat:
           @"Start Balance: %.2f\nBalance: %.2f | Equity: %.2f\nPnL Hari Ini: %@%.2f\nEntry Hari Ini: %ld / %@\nMax Loss: %.1f%@ (-%.2f) | Target: %.1f%@ (+%.2f)",
           self.startBalanceToday,
           self.currentBalance,
           self.currentEquity,
           pnl >= 0 ? @"+" : @"-", fabs(pnl),
           (long)self.tradesToday,
           self.maxTradesPerDay > 0 ? [NSString stringWithFormat:@"%ld", (long)self.maxTradesPerDay] : @"∞",
           self.maxDailyLoss, unit, [self effectiveMaxLossUSD],
           self.dailyProfitTarget, unit, [self effectiveProfitTargetUSD]]
        : @"Buka tab Trade sekali agar Balance & Equity terbaca otomatis.";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"MT5 Risk Guard"
                                                                   message:statusLine
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    BOOL lockedSettings = [self isSettingsLockedToday];

    [sheet addAction:[UIAlertAction actionWithTitle:lockedSettings ? @"Atur Limit Harian (Terkunci Hari Ini)" : @"Atur Limit Harian"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (lockedSettings) {
            [self showToastBanner:@"Setting dikunci sampai besok jam 00:00 biar nggak diubah pas emosi." color:[UIColor systemRedColor]];
        } else {
            [self presentLimitEditor];
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Mode Limit: %@", self.usePercent ? @"Persen (%)" : @"Nominal ($)"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (lockedSettings) {
            [self showToastBanner:@"Setting dikunci hari ini." color:[UIColor systemRedColor]];
            return;
        }
        self.usePercent = !self.usePercent;
        [self saveSettings];
        [self presentDashboard];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Kunci Saat Target Profit: %@", self.lockOnProfitTarget ? @"ON" : @"OFF"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (lockedSettings) {
            [self showToastBanner:@"Setting dikunci hari ini." color:[UIColor systemRedColor]];
            return;
        }
        self.lockOnProfitTarget = !self.lockOnProfitTarget;
        [self saveSettings];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"Pre-Trade Checklist: %@", self.preTradeCheckEnabled ? @"ON" : @"OFF"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        self.preTradeCheckEnabled = !self.preTradeCheckEnabled;
        [self saveSettings];
    }]];

    if (!lockedSettings) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Kunci Setting Sampai Besok (Anti-Ubah)"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction * _Nonnull action) {
            [[NSUserDefaults standardUserDefaults] setObject:RGTodayString() forKey:kRGSettingsLockedDate];
            [[NSUserDefaults standardUserDefaults] synchronize];
            [self showToastBanner:@"Setting Risk Guard dikunci sampai besok 00:00!" color:[UIColor systemBlueColor]];
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:@"Sync Starting Balance ke Sekarang"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            [self syncStartBalanceToCurrent];
            [self showToastBanner:@"Starting Balance hari ini diperbarui." color:[UIColor systemBlueColor]];
        }]];

        [sheet addAction:[UIAlertAction actionWithTitle:self.enabled ? @"Nonaktifkan Risk Guard" : @"Aktifkan Risk Guard"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            self.enabled = !self.enabled;
            [self saveSettings];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleCancel handler:nil]];

    // iPad popover safety
    if (sheet.popoverPresentationController && self.hudView) {
        sheet.popoverPresentationController.sourceView = self.hudView;
        sheet.popoverPresentationController.sourceRect = self.hudView.bounds;
    }

    [topVC presentViewController:sheet animated:YES completion:nil];
}

- (void)presentLimitEditor {
    UIViewController *topVC = RGTopViewController();
    if (!topVC) return;

    NSString *unit = self.usePercent ? @"%" : @"$";
    UIAlertController *editor = [UIAlertController alertControllerWithTitle:@"Atur Risk Guard Harian"
                                                                    message:[NSString stringWithFormat:@"Masukkan angka dalam %@ (0 = nonaktif).", unit]
                                                             preferredStyle:UIAlertControllerStyleAlert];

    [editor addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = [NSString stringWithFormat:@"Max Daily Loss (%@)", unit];
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.text = [NSString stringWithFormat:@"%.2f", self.maxDailyLoss];
    }];
    [editor addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = [NSString stringWithFormat:@"Daily Profit Target (%@)", unit];
        tf.keyboardType = UIKeyboardTypeDecimalPad;
        tf.text = [NSString stringWithFormat:@"%.2f", self.dailyProfitTarget];
    }];
    [editor addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"Max Entry per Hari (0 = bebas)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)self.maxTradesPerDay];
    }];
    [editor addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull tf) {
        tf.placeholder = @"Cooldown Setelah Loss (menit, 0 = mati)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)self.revengeCooldownMinutes];
    }];

    [editor addAction:[UIAlertAction actionWithTitle:@"Batal" style:UIAlertActionStyleCancel handler:nil]];
    [editor addAction:[UIAlertAction actionWithTitle:@"Simpan" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        double vLoss = 0, vProfit = 0;
        if (RGParseNumber(editor.textFields[0].text, &vLoss) && vLoss >= 0) self.maxDailyLoss = vLoss;
        if (RGParseNumber(editor.textFields[1].text, &vProfit) && vProfit >= 0) self.dailyProfitTarget = vProfit;
        self.maxTradesPerDay = MAX(0, [editor.textFields[2].text integerValue]);
        self.revengeCooldownMinutes = MAX(0, [editor.textFields[3].text integerValue]);
        [self saveSettings];
        [self showToastBanner:@"Limit Risk Guard disimpan!" color:[UIColor systemGreenColor]];
    }]];

    [topVC presentViewController:editor animated:YES completion:nil];
}

@end

#pragma mark - Pure ObjC Runtime Swizzling Helpers

static void RGSwizzleInstance(const char *className, SEL originalSel, IMP newImp, IMP *outOrigImp) {
    Class cls = objc_getClass(className);
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, originalSel);
    if (!m) return;
    if (outOrigImp) {
        *outOrigImp = method_getImplementation(m);
    }
    method_setImplementation(m, newImp);
}

#pragma mark - Hooked Implementations

// 1. RowBoard hooks (reads Balance & Equity cleanly from CViewTrade summary)
static void (*orig_RowBoard_beginUpdate)(id, SEL) = NULL;
static id   (*orig_RowBoard_nextRowTitle_value)(id, SEL, NSString *, NSString *) = NULL;
static void (*orig_RowBoard_endUpdate)(id, SEL) = NULL;
static NSUInteger gRowBoardCounter = 0;

static void hook_RowBoard_beginUpdate(id self, SEL _cmd) {
    gRowBoardCounter = 0;
    [[MT5RiskGuardManager shared] beginSummaryUpdate];
    if (orig_RowBoard_beginUpdate) orig_RowBoard_beginUpdate(self, _cmd);
}

static id hook_RowBoard_nextRowTitle_value(id self, SEL _cmd, NSString *title, NSString *value) {
    [[MT5RiskGuardManager shared] ingestSummaryRowTitle:title value:value index:gRowBoardCounter];
    gRowBoardCounter++;
    if (orig_RowBoard_nextRowTitle_value) {
        return orig_RowBoard_nextRowTitle_value(self, _cmd, title, value);
    }
    return nil;
}

static void hook_RowBoard_endUpdate(id self, SEL _cmd) {
    if (orig_RowBoard_endUpdate) orig_RowBoard_endUpdate(self, _cmd);
    [[MT5RiskGuardManager shared] endSummaryUpdate];
}

// 2. CViewTrade.OnOpenPosition (tapping '+' button in Trade tab)
static void (*orig_CViewTrade_OnOpenPosition)(id, SEL) = NULL;
static void hook_CViewTrade_OnOpenPosition(id self, SEL _cmd) {
    [[MT5RiskGuardManager shared] guardNewTradeWithContext:@"TradeTab" proceed:^{
        if (orig_CViewTrade_OnOpenPosition) {
            orig_CViewTrade_OnOpenPosition(self, _cmd);
        }
    }];
}

// 3. CViewChart hooks (Trade button + One-Click Trade on Chart)
static void (*orig_CViewChart_Trade)(id, SEL) = NULL;
static void hook_CViewChart_Trade(id self, SEL _cmd) {
    [[MT5RiskGuardManager shared] guardNewTradeWithContext:@"ChartTrade" proceed:^{
        if (orig_CViewChart_Trade) {
            orig_CViewChart_Trade(self, _cmd);
        }
    }];
}

static void (*orig_CViewChart_OneClickTrade)(id, SEL) = NULL;
static void hook_CViewChart_OneClickTrade(id self, SEL _cmd) {
    [[MT5RiskGuardManager shared] guardNewTradeWithContext:@"OneClick" proceed:^{
        if (orig_CViewChart_OneClickTrade) {
            orig_CViewChart_OneClickTrade(self, _cmd);
        }
    }];
}

static void (*orig_CViewChart_OneClickPending)(id, SEL) = NULL;
static void hook_CViewChart_OneClickPending(id self, SEL _cmd) {
    [[MT5RiskGuardManager shared] guardNewTradeWithContext:@"OneClickPending" proceed:^{
        if (orig_CViewChart_OneClickPending) {
            orig_CViewChart_OneClickPending(self, _cmd);
        }
    }];
}

// 4. CTradeRequestController.RequestSend (classic order screen)
// Only guards NEW orders (Position == NULL && OrderID == 0).
// Closing or modifying existing positions/orders is ALWAYS allowed!
static void (*orig_CTradeRequestController_RequestSend)(id, SEL) = NULL;
static void hook_CTradeRequestController_RequestSend(id self, SEL _cmd) {
    const void *pos = NULL;
    unsigned long long orderID = 0;

    SEL selPos = NSSelectorFromString(@"Position");
    if ([self respondsToSelector:selPos]) {
        pos = ((const void *(*)(id, SEL))objc_msgSend)(self, selPos);
    }
    SEL selOrder = NSSelectorFromString(@"OrderID");
    if ([self respondsToSelector:selOrder]) {
        orderID = ((unsigned long long (*)(id, SEL))objc_msgSend)(self, selOrder);
    }

    BOOL isClosingOrModifying = (pos != NULL || orderID != 0);
    if (isClosingOrModifying) {
        if (orig_CTradeRequestController_RequestSend) {
            orig_CTradeRequestController_RequestSend(self, _cmd);
        }
        return;
    }

    MT5RiskGuardManager *mgr = [MT5RiskGuardManager shared];
    if (mgr.enabled && [mgr currentLockReason] != RGLockReasonNone) {
        [mgr showLockAlertForReason:[mgr currentLockReason]];
        return;
    }

    [mgr recordNewTradeAttempt];
    if (orig_CTradeRequestController_RequestSend) {
        orig_CTradeRequestController_RequestSend(self, _cmd);
    }
}

// 5. Swift TradeRequestController bottom sheet (show warning immediately if locked)
static void (*orig_SwiftTRC_viewDidAppear)(id, SEL, BOOL) = NULL;
static void hook_SwiftTRC_viewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_SwiftTRC_viewDidAppear) {
        orig_SwiftTRC_viewDidAppear(self, _cmd, animated);
    }
    MT5RiskGuardManager *mgr = [MT5RiskGuardManager shared];
    if (mgr.enabled && [mgr currentLockReason] != RGLockReasonNone) {
        [mgr showLockAlertForReason:[mgr currentLockReason]];
    }
}

#pragma mark - Constructor (Entry Point)

__attribute__((constructor))
static void MT5RiskGuardInit(void) {
    @autoreleasepool {
        // Install ObjC hooks immediately
        RGSwizzleInstance("RowBoard",
                          NSSelectorFromString(@"beginUpdate"),
                          (IMP)hook_RowBoard_beginUpdate,
                          (IMP *)&orig_RowBoard_beginUpdate);
        RGSwizzleInstance("RowBoard",
                          NSSelectorFromString(@"nextRowTitle:value:"),
                          (IMP)hook_RowBoard_nextRowTitle_value,
                          (IMP *)&orig_RowBoard_nextRowTitle_value);
        RGSwizzleInstance("RowBoard",
                          NSSelectorFromString(@"endUpdate"),
                          (IMP)hook_RowBoard_endUpdate,
                          (IMP *)&orig_RowBoard_endUpdate);

        RGSwizzleInstance("CViewTrade",
                          NSSelectorFromString(@"OnOpenPosition"),
                          (IMP)hook_CViewTrade_OnOpenPosition,
                          (IMP *)&orig_CViewTrade_OnOpenPosition);

        RGSwizzleInstance("CViewChart",
                          NSSelectorFromString(@"Trade"),
                          (IMP)hook_CViewChart_Trade,
                          (IMP *)&orig_CViewChart_Trade);
        RGSwizzleInstance("CViewChart",
                          NSSelectorFromString(@"OneClickTrade"),
                          (IMP)hook_CViewChart_OneClickTrade,
                          (IMP *)&orig_CViewChart_OneClickTrade);
        RGSwizzleInstance("CViewChart",
                          NSSelectorFromString(@"OneClickPending"),
                          (IMP)hook_CViewChart_OneClickPending,
                          (IMP *)&orig_CViewChart_OneClickPending);

        RGSwizzleInstance("CTradeRequestController",
                          NSSelectorFromString(@"RequestSend"),
                          (IMP)hook_CTradeRequestController_RequestSend,
                          (IMP *)&orig_CTradeRequestController_RequestSend);

        RGSwizzleInstance("_TtC19MetaTrader5Terminal22TradeRequestController",
                          @selector(viewDidAppear:),
                          (IMP)hook_SwiftTRC_viewDidAppear,
                          (IMP *)&orig_SwiftTRC_viewDidAppear);

        // Attach HUD once UI window is ready
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[MT5RiskGuardManager shared] installHUDIfNeeded];
        });
    }
}
