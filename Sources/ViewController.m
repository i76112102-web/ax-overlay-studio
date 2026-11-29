#import "ViewController.h"
#import "Theme.h"
#import "GradientBackgroundView.h"
#import "FloatingOverlay.h"
#import "KernelBridge.h"
#import "CrossAppOverlayController.h"
#import "AXHIDTouchManager.h"
#import "AXCapabilityDiagnostics.h"
#import "AXSBHostProbe.h"
#import "darksword_api_shim.h"
#include <stdlib.h>
#include <string.h>

static NSString *const AXTargetAppBundleID = @"com.tencent.smoba";

static NSString *const AXTargetURLString = @"ws742c7c089a1572be000a://";
static NSString *const AXTargetFallbackURLString = @"smoba1104466820://";

typedef NS_ENUM(NSInteger, AXLaunchState) {
    AXLaunchStateIdle = 0,
    AXLaunchStateStartingBackend,
    AXLaunchStateKernelReady,
    AXLaunchStateInstallingOverlay,
    AXLaunchStateLaunchingTargetApp,
    AXLaunchStateCompleted,
    AXLaunchStateFailed
};

static NSString *NSStringFromLaunchState(AXLaunchState state) {
    switch (state) {
        case AXLaunchStateIdle:              return @"idle";
        case AXLaunchStateStartingBackend:   return @"starting_backend";
        case AXLaunchStateKernelReady:       return @"kernel_ready";
        case AXLaunchStateInstallingOverlay: return @"installing_overlay";
        case AXLaunchStateLaunchingTargetApp:return @"launching_target";
        case AXLaunchStateCompleted:         return @"completed";
        case AXLaunchStateFailed:            return @"failed";
        default:                             return @"unknown";
    }
}

@interface ViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *themeLabel;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIProgressView *launchProgressView;
@property (nonatomic, strong) UIButton *kernelInitButton;
@property (nonatomic, strong) UIButton *themeButton;
@property (nonatomic, strong) UIButton *localFloatButton;
@property (nonatomic, strong) UIButton *crossAppButton;
@property (nonatomic, strong) UIView *heroCard;
@property (nonatomic, strong) UIView *statusCard;
@property (nonatomic, strong) UIImageView *heroIcon;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIView *navCard;
@property (nonatomic, strong) UIView *toggleView;
@property (nonatomic, strong) UILabel *statusTitle;
@property (nonatomic, strong) UIView *dragPad;   // step19: 跨 App 球拖动垫
@property (nonatomic, assign) AXLaunchState launchState;
@property (nonatomic, assign) BOOL launchCompleted;
@property (nonatomic, assign) BOOL overlayInstalling;
@end

@implementation ViewController

- (void)loadView {
    self.view = [[GradientBackgroundView alloc] initWithFrame:[UIScreen mainScreen].bounds];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Vanta HUD";
    self.navigationController.navigationBar.hidden = YES;
    [self buildUI];
    [self applyTheme];
    // Core-SET 模式吸收：只读宿主探测，不改变当前窗口主体。
    // 后台执行，避免 dlopen/objc 查询影响首屏；探测结果只用于诊断与能力位。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        BOOL hostReady = [[AXSBHostProbe shared] probeOnce];
        AXCapabilityDiagnostics *diag = [AXCapabilityDiagnostics shared];
        [diag setCapability:AXCapabilityHost enabled:hostReady];
        [diag setStep:@"host-probe" reason:hostReady ? @"SB host symbols visible" : @"SB host symbols unavailable"];
        [diag emit];
    });
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applyTheme)
                                                 name:@"AXThemeDidChangeNotification"
                                               object:nil];
    // 测试版自动触发：dvt launch --env AXAUTO=1 时，延迟自动执行 内核初始化 → 注入 SpringBoard。
    // 绕开 AXAccessibilityAudit.perform_press 对自定义 UIButton 不触发 TouchUpInside 的问题。
    const char *autoEnv = getenv("AXAUTO");
    if (autoEnv != NULL && strcmp(autoEnv, "1") == 0) {
        // AXHIDFIRST=1：内核 ds_run 会打死"之后"注册的 BKS HID callback（真机对照：
        // 内核注入后注册 → CALLBACK_HITS=0；无内核注入 → CALLBACK_ALIVE=1）。
        // 因此在内核注入之前先用真实 handler 注册 HID（0.3s），内核注入延后到 2.0s。
        // 后续 installOverlayForLaunch 再次调用 startHIDChainForOverlay 时
        // AXHIDTouchManager 的 once 保护会 skip 注册，保留这次内核前注册的 callback。
        const char *hidFirst = getenv("AXHIDFIRST");
        if (hidFirst != NULL && strcmp(hidFirst, "1") == 0) {
            NSLog(@"[AXLaunch] AXHIDFIRST=1 -> register real HID handler before kernel init");
            [self performSelector:@selector(startHIDChainForOverlay) withObject:nil afterDelay:0.3];
        }
        [self performSelector:@selector(autoSequence) withObject:nil afterDelay:2.0];
    }

    // 采集专用独立入口：AXEVIDENCE=1 时直接注册 HID 并开启证据采集，
    // 不经过内核初始化 / HUD 注入（内核 ds_run 可能阻塞，不能让它挡住 HID 证据采集）。
    // 严格匹配 "1"；未设置 / 非 1 不进入，不改变正常启动行为。
    const char *evidenceEnv = getenv("AXEVIDENCE");
    if (evidenceEnv != NULL && strcmp(evidenceEnv, "1") == 0) {
        NSLog(@"[AXEVIDENCE] independent entry: AXEVIDENCE=1, register HID directly");
        // 延迟到 viewDidLoad 返回后执行，避免在主线程启动流程中同步注册；
        // AXHIDTouchManager 内部 running/lifecycle queue 保证重复调用不重复注册。
        [self performSelector:@selector(independentEvidenceEntry) withObject:nil afterDelay:0.5];
    }
}

// 独立采集入口：只开采集 + 注册 HID，不碰内核 / HUD / 门控。
// moveHandler / tapHandler 为空操作：path 门控关闭时本就没有坐标，不需要移动/点击。
- (void)independentEvidenceEntry {
    AXHIDTouchManager *hid = [AXHIDTouchManager sharedManager];
    if ([hid running]) {
        NSLog(@"[AXEVIDENCE] HID already running, skip independent registration");
        return;
    }
    [hid ax_setEvidenceCapture:YES];
    // AXHIDFIRST/AXREGAFTER=1：独立入口只开采集，不注册。
    // 注册交给 startHIDChainForOverlay（AXHIDFIRST 在内核前，否则在 overlay 后）。
    const char *regAfter = getenv("AXREGAFTER");
    const char *hidFirst = getenv("AXHIDFIRST");
    if ((regAfter != NULL && strcmp(regAfter, "1") == 0) ||
        (hidFirst != NULL && strcmp(hidFirst, "1") == 0)) {
        NSLog(@"[AXEVIDENCE] defer HID registration to startHIDChainForOverlay (AXHIDFIRST/AXREGAFTER)");
        return;
    }
    BOOL ok = [hid startWithCenterProvider:^CGPoint(void) {
        return [[CrossAppOverlayController sharedController] currentOverlayCenter];
    } moveHandler:^(CGPoint point) {
        // 采集阶段不执行移动；path 门控关闭也不会走到这里。
        NSLog(@"[AXEVIDENCE] moveHandler invoked (unexpected in capture mode): (%.1f,%.1f)", point.x, point.y);
    } tapHandler:^{
        NSLog(@"[AXEVIDENCE] tapHandler invoked (unexpected in capture mode)");
    }];
    NSLog(@"[AXEVIDENCE] independent HID register result=%d", ok ? 1 : 0);
    [self syncHIDCapabilityFromSnapshot];
}

// 从 HID 只读快照同步能力位。仅在真实事件/诊断点调用，不修改 HID 状态机。
- (void)syncHIDCapabilityFromSnapshot {
    NSDictionary<NSString *, id> *snap = [[AXHIDTouchManager sharedManager] ax_diagnosticSnapshot];
    AXCapabilityDiagnostics *diag = [AXCapabilityDiagnostics shared];
    BOOL callbackAlive = [snap[@"callbackAlive"] boolValue];
    NSInteger fieldTrust = [snap[@"fieldTrust"] integerValue];
    BOOL pathGate = [snap[@"pathGate"] boolValue];
    [diag setGeneration:[snap[@"generation"] unsignedLongLongValue]];
    [diag setCapability:AXCapabilityInput enabled:callbackAlive];
    [diag setCapability:AXCapabilityHID enabled:(fieldTrust >= 2)];
    [diag setCapability:AXCapabilityPathGate enabled:pathGate];
    [diag emit];
}

- (void)autoSequence {
    [self startLaunchSequence];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)buildUI {
    UIView *heroCard = [[UIView alloc] init];
    heroCard.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard.layer setCornerRadius:30.0 * [Theme scale]];
    [self.view addSubview:heroCard];
    self.heroCard = heroCard;

    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:38.0
                                                                                          weight:UIImageSymbolWeightBold];
    UIImage *glyph = [[UIImage systemImageNamed:@"cube.transparent" compatibleWithTraitCollection:nil]
                      imageWithConfiguration:config];
    UIImageView *heroIcon = [[UIImageView alloc] initWithImage:glyph];
    heroIcon.translatesAutoresizingMaskIntoConstraints = NO;
    heroIcon.userInteractionEnabled = YES;
    [heroIcon addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(themeAction)]];
    [heroCard addSubview:heroIcon];
    self.heroIcon = heroIcon;

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"Vanta HUD";
    title.font = [Theme fontHero];
    [title addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                       action:@selector(themeAction)]];
    title.userInteractionEnabled = YES;
    [heroCard addSubview:title];
    self.titleLabel = title;

    UILabel *themeLabel = [[UILabel alloc] init];
    themeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    themeLabel.font = [Theme fontFootnote];
    [themeLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(themeAction)]];
    themeLabel.userInteractionEnabled = YES;
    [heroCard addSubview:themeLabel];
    self.themeLabel = themeLabel;

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.numberOfLines = 0;
    subtitle.font = [Theme fontLabel];
    subtitle.text = @"VERSION 1.5.3 · Cross-App HUD · 启动后拉起目标应用";
    [heroCard addSubview:subtitle];
    self.subtitleLabel = subtitle;

    UIView *navCard = [Theme navigationCardWithTitle:@"跨 App 悬浮" subtitle:@"SpringBoard overlay" index:1];
    navCard.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:navCard];
    self.navCard = navCard;

    UIView *toggle = [Theme toggleViewOn:YES];
    toggle.translatesAutoresizingMaskIntoConstraints = NO;
    [heroCard addSubview:toggle];
    self.toggleView = toggle;

    UIView *statusCard = [[UIView alloc] init];
    statusCard.translatesAutoresizingMaskIntoConstraints = NO;
    [statusCard.layer setCornerRadius:22.0 * [Theme scale]];
    [self.view addSubview:statusCard];
    self.statusCard = statusCard;

    UILabel *statusTitle = [[UILabel alloc] init];
    statusTitle.translatesAutoresizingMaskIntoConstraints = NO;
    statusTitle.text = @"运行状态";
    statusTitle.font = [Theme fontFootnote];
    [statusCard addSubview:statusTitle];
    self.statusTitle = statusTitle;

    UILabel *statusLabel = [[UILabel alloc] init];
    statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    statusLabel.numberOfLines = 0;
    statusLabel.font = [Theme fontLabel];
    statusLabel.text = @"状态：等待操作";
    [statusCard addSubview:statusLabel];
    self.statusLabel = statusLabel;

    // 图1：主操作按钮「启动应用」+ 进度条。状态进度达到 100% 且不回退。
    UIButton *startButton = [Theme visionButtonWithTitle:@"启动应用"];
    [startButton addTarget:self action:@selector(startButtonAction) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:startButton];
    self.startButton = startButton;

    UIProgressView *progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    progress.translatesAutoresizingMaskIntoConstraints = NO;
    progress.progress = 0.0f;
    progress.progressTintColor = [Theme accent];
    progress.trackTintColor = [[Theme muted] colorWithAlphaComponent:0.25];
    progress.layer.cornerRadius = 3.0;
    progress.clipsToBounds = YES;
    [self.view addSubview:progress];
    self.launchProgressView = progress;

    UIButton *themeButton = [Theme visionButtonWithTitle:@"切换主题（7 套）"];
    [themeButton addTarget:self action:@selector(themeAction) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:themeButton];
    self.themeButton = themeButton;

    UIButton *kernelInitButton = [Theme visionButtonWithTitle:@"初始化内核"];
    [kernelInitButton addTarget:self action:@selector(kernelInitAction) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:kernelInitButton];
    self.kernelInitButton = kernelInitButton;

    UIButton *localButton = [Theme visionButtonWithTitle:@"显示本机悬浮图标"];
    [localButton addTarget:self action:@selector(localFloatAction) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:localButton];
    self.localFloatButton = localButton;

    UIButton *crossButton = [Theme visionButtonWithTitle:@"注入 SpringBoard 跨 App 悬浮"];
    [crossButton addTarget:self action:@selector(crossAppAction) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:crossButton];
    self.crossAppButton = crossButton;

    // step19: 跨 App 球拖动垫 —— pan 手势通过 kcall 实时移动 SpringBoard 里的悬浮球。
    UIView *dragPad = [[UIView alloc] init];
    dragPad.translatesAutoresizingMaskIntoConstraints = NO;
    dragPad.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.18];
    dragPad.layer.cornerRadius = 18.0;
    dragPad.userInteractionEnabled = YES;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handleDragPad:)];
    [dragPad addGestureRecognizer:pan];
    UILabel *dragHint = [[UILabel alloc] init];
    dragHint.translatesAutoresizingMaskIntoConstraints = NO;
    dragHint.text = @"↔ 拖动这里移动跨 App 悬浮球";
    dragHint.font = [Theme fontFootnote];
    dragHint.textColor = [Theme ink];
    dragHint.textAlignment = NSTextAlignmentCenter;
    [dragPad addSubview:dragHint];
    [NSLayoutConstraint activateConstraints:@[
        [dragHint.centerXAnchor constraintEqualToAnchor:dragPad.centerXAnchor],
        [dragHint.centerYAnchor constraintEqualToAnchor:dragPad.centerYAnchor],
        [dragHint.leadingAnchor constraintEqualToAnchor:dragPad.leadingAnchor constant:8],
        [dragHint.trailingAnchor constraintEqualToAnchor:dragPad.trailingAnchor constant:-8]
    ]];
    [self.view addSubview:dragPad];
    self.dragPad = dragPad;

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    CGFloat pad = AXLayoutCompactPad * [Theme scale];
    [NSLayoutConstraint activateConstraints:@[
        [heroCard.topAnchor constraintEqualToAnchor:guide.topAnchor constant:pad * 2],
        [heroCard.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:pad * 2],
        [heroCard.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-pad * 2],

        [heroIcon.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:pad * 2],
        [heroIcon.topAnchor constraintEqualToAnchor:heroCard.topAnchor constant:pad * 2],
        [heroIcon.widthAnchor constraintEqualToConstant:44.0 * [Theme scale]],
        [heroIcon.heightAnchor constraintEqualToConstant:44.0 * [Theme scale]],

        [title.topAnchor constraintEqualToAnchor:heroIcon.bottomAnchor constant:pad],
        [title.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:pad * 2],
        [title.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-pad * 2],

        [themeLabel.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:4.0],
        [themeLabel.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [themeLabel.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],

        [subtitle.topAnchor constraintEqualToAnchor:themeLabel.bottomAnchor constant:pad],
        [subtitle.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:pad * 2],
        [subtitle.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor constant:-pad * 2],

        [navCard.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:pad],
        [navCard.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor constant:pad * 2],
        [navCard.widthAnchor constraintEqualToConstant:[Theme navCardWidth]],
        [navCard.heightAnchor constraintEqualToConstant:[Theme navCardHeight]],

        [toggle.centerYAnchor constraintEqualToAnchor:navCard.centerYAnchor],
        [toggle.leadingAnchor constraintEqualToAnchor:navCard.trailingAnchor constant:pad],
        [toggle.widthAnchor constraintEqualToConstant:[Theme toggleWidth]],
        [toggle.heightAnchor constraintEqualToConstant:[Theme toggleHeight]],
        [toggle.trailingAnchor constraintLessThanOrEqualToAnchor:heroCard.trailingAnchor constant:-pad * 2],
        [navCard.bottomAnchor constraintEqualToAnchor:heroCard.bottomAnchor constant:-pad * 2],

        [statusCard.topAnchor constraintEqualToAnchor:heroCard.bottomAnchor constant:pad],
        [statusCard.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [statusCard.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],

        [statusTitle.topAnchor constraintEqualToAnchor:statusCard.topAnchor constant:pad * 1.5],
        [statusTitle.leadingAnchor constraintEqualToAnchor:statusCard.leadingAnchor constant:pad * 1.5],
        [statusTitle.trailingAnchor constraintEqualToAnchor:statusCard.trailingAnchor constant:-pad * 1.5],

        [statusLabel.topAnchor constraintEqualToAnchor:statusTitle.bottomAnchor constant:pad * 0.6],
        [statusLabel.leadingAnchor constraintEqualToAnchor:statusTitle.leadingAnchor],
        [statusLabel.trailingAnchor constraintEqualToAnchor:statusTitle.trailingAnchor],
        [statusLabel.bottomAnchor constraintEqualToAnchor:statusCard.bottomAnchor constant:-pad * 1.5],

        [startButton.topAnchor constraintEqualToAnchor:statusCard.bottomAnchor constant:pad * 2],
        [startButton.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [startButton.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],
        [startButton.heightAnchor constraintEqualToConstant:48.0 * [Theme scale]],

        [progress.topAnchor constraintEqualToAnchor:startButton.bottomAnchor constant:pad * 0.8],
        [progress.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [progress.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],
        [progress.heightAnchor constraintEqualToConstant:6.0],

        [themeButton.topAnchor constraintEqualToAnchor:progress.bottomAnchor constant:pad * 1.2],
        [themeButton.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [themeButton.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],
        [themeButton.heightAnchor constraintEqualToConstant:44.0 * [Theme scale]],

        [kernelInitButton.topAnchor constraintEqualToAnchor:themeButton.bottomAnchor constant:pad],
        [kernelInitButton.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [kernelInitButton.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],
        [kernelInitButton.heightAnchor constraintEqualToConstant:44.0 * [Theme scale]],

        [localButton.topAnchor constraintEqualToAnchor:kernelInitButton.bottomAnchor constant:pad],
        [localButton.leadingAnchor constraintEqualToAnchor:kernelInitButton.leadingAnchor],
        [localButton.trailingAnchor constraintEqualToAnchor:kernelInitButton.trailingAnchor],
        [localButton.heightAnchor constraintEqualToAnchor:kernelInitButton.heightAnchor],

        [crossButton.topAnchor constraintEqualToAnchor:localButton.bottomAnchor constant:pad],
        [crossButton.leadingAnchor constraintEqualToAnchor:kernelInitButton.leadingAnchor],
        [crossButton.trailingAnchor constraintEqualToAnchor:kernelInitButton.trailingAnchor],
        [crossButton.heightAnchor constraintEqualToAnchor:kernelInitButton.heightAnchor],

        // step19: 拖动垫放在最后一个按钮下方。
        [self.dragPad.topAnchor constraintEqualToAnchor:crossButton.bottomAnchor constant:pad],
        [self.dragPad.leadingAnchor constraintEqualToAnchor:kernelInitButton.leadingAnchor],
        [self.dragPad.trailingAnchor constraintEqualToAnchor:kernelInitButton.trailingAnchor],
        [self.dragPad.heightAnchor constraintEqualToConstant:52.0 * [Theme scale]]
    ]];
}

- (void)applyTheme {
    AXThemePalette p = [Theme sharedTheme].material;
    self.view.backgroundColor = AXUIColor(p.field);
    self.titleLabel.textColor = [Theme ink];
    self.subtitleLabel.textColor = [Theme muted];
    self.themeLabel.textColor = [Theme muted];
    self.themeLabel.text = [NSString stringWithFormat:@"主题 %lu/7 · 点击标题或按钮切换",
                            (unsigned long)([Theme sharedTheme].paletteIndex + 1)];
    self.statusTitle.textColor = [Theme muted];
    self.statusLabel.textColor = [Theme ink];
    self.heroIcon.tintColor = [Theme accent];

    // 按报告尺寸重建 Navigation 卡（208×64*s）与 Toggle（44×24*s）。
    UIView *oldNav = self.navCard;
    UIView *newNav = [Theme navigationCardWithTitle:@"跨 App 悬浮" subtitle:@"SpringBoard overlay" index:1];
    newNav.translatesAutoresizingMaskIntoConstraints = NO;
    [self.heroCard insertSubview:newNav aboveSubview:oldNav];
    [NSLayoutConstraint activateConstraints:@[
        [newNav.topAnchor constraintEqualToAnchor:oldNav.topAnchor],
        [newNav.leadingAnchor constraintEqualToAnchor:oldNav.leadingAnchor],
        [newNav.widthAnchor constraintEqualToConstant:[Theme navCardWidth]],
        [newNav.heightAnchor constraintEqualToConstant:[Theme navCardHeight]]
    ]];
    [oldNav removeFromSuperview];
    self.navCard = newNav;

    UIView *oldToggle = self.toggleView;
    UIView *newToggle = [Theme toggleViewOn:YES];
    newToggle.translatesAutoresizingMaskIntoConstraints = NO;
    [self.heroCard insertSubview:newToggle aboveSubview:oldToggle];
    [NSLayoutConstraint activateConstraints:@[
        [newToggle.centerYAnchor constraintEqualToAnchor:newNav.centerYAnchor],
        [newToggle.leadingAnchor constraintEqualToAnchor:newNav.trailingAnchor constant:AXLayoutCompactPad * [Theme scale]],
        [newToggle.widthAnchor constraintEqualToConstant:[Theme toggleWidth]],
        [newToggle.heightAnchor constraintEqualToConstant:[Theme toggleHeight]]
    ]];
    [oldToggle removeFromSuperview];
    self.toggleView = newToggle;

    [self applyShell:self.heroCard palette:p radius:30.0 * [Theme scale]];
    [self applyShell:self.statusCard palette:p radius:22.0 * [Theme scale]];
    NSArray<UIButton *> *buttons = @[self.startButton, self.themeButton, self.kernelInitButton, self.localFloatButton, self.crossAppButton];
    for (UIButton *button in buttons) {
        NSMutableArray<CALayer *> *remove = [NSMutableArray array];
        for (CALayer *layer in button.layer.sublayers) {
            if ([layer isKindOfClass:[CAGradientLayer class]] || [layer isKindOfClass:[CAShapeLayer class]]) {
                [remove addObject:layer];
            }
        }
        for (CALayer *layer in remove) {
            [layer removeFromSuperlayer];
        }
        [Theme applyLiquidBodyToView:button palette:p radius:[Theme buttonRadius] opacity:1.0];
        [Theme applyLiquidEdgesToView:button palette:p radius:[Theme buttonRadius] emphasis:0.0];
        [button.titleLabel setFont:[Theme fontBody]];
        [button setTitleColor:[Theme ink] forState:UIControlStateNormal];
        [button setTitleColor:[Theme onAccent] forState:UIControlStateHighlighted];
    }
}

- (void)applyShell:(UIView *)view palette:(AXThemePalette)p radius:(CGFloat)radius {
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:[UIVisualEffectView class]]) {
            [sub removeFromSuperview];
        }
    }
    NSMutableArray<CALayer *> *remove = [NSMutableArray array];
    for (CALayer *layer in view.layer.sublayers) {
        if ([layer isKindOfClass:[CAGradientLayer class]] || [layer isKindOfClass:[CAShapeLayer class]]) {
            [remove addObject:layer];
        }
    }
    for (CALayer *layer in remove) {
        [layer removeFromSuperlayer];
    }
    [Theme applyShellToView:view palette:p radius:radius scale:[Theme scale] alpha:1.0];
}

// 标题、Emblem 图标或专用按钮均循环 7 套主题。
- (void)themeAction {
    [[Theme sharedTheme] advancePalette];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"AXThemeDidChangeNotification" object:nil];
}

- (void)setStatus:(NSString *)text {
    self.statusLabel.text = text;
}

#pragma mark - 图1 启动流程状态机

- (void)startButtonAction {
    [self startLaunchSequence];
}

- (void)setLaunchState:(AXLaunchState)state progress:(float)progress status:(NSString *)status {
    self.launchState = state;
    AXCapabilityDiagnostics *diag = [AXCapabilityDiagnostics shared];
    [diag setStep:NSStringFromLaunchState(state) reason:status];
    [diag emit];
    [self.launchProgressView setProgress:progress animated:progress > 0.0f];
    [self setStatus:status];
    self.startButton.enabled = (state == AXLaunchStateIdle || state == AXLaunchStateFailed);
    if (state == AXLaunchStateCompleted) {
        self.launchCompleted = YES;
        self.launchProgressView.progress = 1.0f;
        [self setStatus:@"服务启动完成 · 100%"];
    }
}

// 图1：用户点击「启动应用」。进度绑定真实步骤，不用定时器假装成功。
// 内核回调 -> overlay 安装成功 -> 目标 App 启动尝试 -> 100% 且回退。
- (void)startLaunchSequence {
    if (self.launchState == AXLaunchStateStartingBackend ||
        self.launchState == AXLaunchStateKernelReady ||
        self.launchState == AXLaunchStateInstallingOverlay ||
        self.launchState == AXLaunchStateLaunchingTargetApp ||
        self.launchCompleted) {
        NSLog(@"[AXLaunch] 忽略重复启动，当前 state=%ld", (long)self.launchState);
        return;
    }
    self.launchCompleted = NO;
    [self setLaunchState:AXLaunchStateStartingBackend progress:0.08f
                  status:@"状态：启动服务 · 初始化内核中…"];

    [[KernelBridge sharedBridge] initializeKernelWithCompletion:^(BOOL success, NSString *message) {
        NSLog(@"[AXLaunch] kernel completion fired success=%d msg=%@", success ? 1 : 0, message);
        if (!success) {
            [self setLaunchState:AXLaunchStateFailed progress:self.launchProgressView.progress
                          status:[NSString stringWithFormat:@"状态：内核初始化失败\n%@",
                                  message ?: @""]];
            return;
        }
        [self setLaunchState:AXLaunchStateKernelReady progress:0.45f
                      status:@"状态：内核就绪 · 准备注入 SpringBoard"];
        [[AXCapabilityDiagnostics shared] setCapability:AXCapabilityKernel enabled:YES];
        // step32 对照实验：AXKERNELONLY=1 只跑内核，不注入 overlay、不二次 start HID。
        // 用来判定"内核利用本身是否打死 BKS HID 回调"。
        const char *kernelOnly = getenv("AXKERNELONLY");
        if (kernelOnly != NULL && strcmp(kernelOnly, "1") == 0) {
            NSLog(@"[AXLaunch] AXKERNELONLY=1 -> skip overlay install / second HID start");
            [self setLaunchState:AXLaunchStateKernelReady progress:0.45f
                          status:@"状态：仅内核实验（跳过 HUD 注入）"];
            return;
        }
        [self installOverlayForLaunch];
    }];
}

// 安装跨 App HUD。复用现有 crossAppAction 的窗口主体，只做幂等保护和状态回写。
- (void)installOverlayForLaunch {
    if (self.overlayInstalling) {
        return;
    }
    self.overlayInstalling = YES;
    [self setLaunchState:AXLaunchStateInstallingOverlay progress:0.62f
                  status:@"状态：注入 SpringBoard 跨 App HUD…"];

    CrossAppOverlayController *controller = [CrossAppOverlayController sharedController];
    NSError *error = nil;
    NSLog(@"[AXLaunch] installCrossAppOverlay BEGIN");
    BOOL ok = [controller installCrossAppOverlayWithWindowLevel:10000000.0 error:&error];
    NSLog(@"[AXLaunch] installCrossAppOverlay RETURN ok=%d err=%@", ok ? 1 : 0, error.localizedDescription);
    self.overlayInstalling = NO;
    if (!ok) {
        [self setLaunchState:AXLaunchStateFailed progress:self.launchProgressView.progress
                      status:[NSString stringWithFormat:@"状态：HUD 注入失败\n%@",
                              error.localizedDescription ?: @"未知错误"]];
        return;
    }

    CrossAppOverlayController *diagController = [CrossAppOverlayController sharedController];
    [[AXCapabilityDiagnostics shared] setCapability:AXCapabilityRemote enabled:[diagController isRemoteReady]];
    [[AXCapabilityDiagnostics shared] setCapability:AXCapabilityOverlay enabled:YES];

    // 启动 HID 全局触摸链（点击/拖动），沿用现有逻辑，但不在这里实现面板。
    [self startHIDChainForOverlay];

    [self setLaunchState:AXLaunchStateLaunchingTargetApp progress:0.86f
                  status:@"状态：HUD 就绪 · 正在拉起目标应用…"];
    // 进度 100% 与服务完成绑定：HUD 安装成功后即视为服务完成，再拉起目标 App。
    [self setLaunchState:AXLaunchStateCompleted progress:1.0f
                  status:@"服务启动完成 · 100%"];
    // AXNOLAUNCH=1：服务完成但不拉起目标 App，让 VantaHUD 保持前台，
    // 用于验证 App 进程 HID callback 在前台的点球 → CONTROL 面板闭环。
    const char *noLaunch = getenv("AXNOLAUNCH");
    if (noLaunch != NULL && strcmp(noLaunch, "1") == 0) {
        NSLog(@"[AXLaunch] AXNOLAUNCH=1 -> skip launchTargetApp, stay foreground");
    } else {
        [self launchTargetAppAfterServiceReady];
    }
}

- (void)startHIDChainForOverlay {
    AXHIDTouchManager *hid = [AXHIDTouchManager sharedManager];

    // 证据采集触发：AXEVIDENCE=1 时在注册 callback 之前开启采集，
    // 保证开关早于 HID callback 注册，早期事件不丢失。
    // 严格匹配值 "1"：未设置或值不是 "1" 一律不开启，不改变正常启动行为。
    const char *evidenceEnv = getenv("AXEVIDENCE");
    BOOL evidenceOn = (evidenceEnv != NULL && strcmp(evidenceEnv, "1") == 0);
    if (evidenceOn) {
        [hid ax_setEvidenceCapture:YES];
        NSLog(@"[AXEVIDENCE] evidence capture ON (before HID register)");
    } else {
        [hid ax_setEvidenceCapture:NO];
        NSLog(@"[AXEVIDENCE] not set or != 1, evidence capture OFF");
    }

    [hid startWithCenterProvider:^CGPoint(void) {
        return [[CrossAppOverlayController sharedController] currentOverlayCenter];
    } moveHandler:^(CGPoint point) {
        // step30: 只投递请求，不在 HID 回调线程做 RemoteCall。
        // 真正的 setFrame 在 controller 的串行远程队列上跑，并自动合并中间帧。
        [[CrossAppOverlayController sharedController] requestOverlayMoveToPoint:point];
        [self syncHIDCapabilityFromSnapshot];
    } tapHandler:^{
        NSLog(@"[AXHID] tap ball");
        [self syncHIDCapabilityFromSnapshot];
        // step30: 面板切换与移动共用同一条串行远程队列，避免并发 RemoteCall 互相踩。
        [[CrossAppOverlayController sharedController] requestControlPanelToggle];
    }];
}

// 目标 App 的 scheme 来自设备实测 Info.plist（见 _re/EVIDENCE_CAPTURE_PLAN.md）：
// com.tencent.smoba / smoba.app / CFBundleURLSchemes 含 ws742c7c089a1572be000a 与 smoba1104466820。
// 不猜测 com.tencent.tmgp.sgame（国服 App Store 包名是 com.tencent.smoba）。
- (void)launchTargetAppAfterServiceReady {
    UIApplication *app = [UIApplication sharedApplication];
    NSArray<NSString *> *candidates = @[AXTargetURLString, AXTargetFallbackURLString];
    BOOL opened = NO;
    for (NSString *urlString in candidates) {
        NSURL *url = [NSURL URLWithString:urlString];
        if (url == nil) continue;
        if ([app canOpenURL:url]) {
            // 部署目标 iOS 16.5，openURL:options:completionHandler: 全程可用。
            [app openURL:url options:@{} completionHandler:^(BOOL success) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self setStatus:[NSString stringWithFormat:
                                     @"服务启动完成 · 100%%\n目标应用拉起%@",
                                     success ? @"成功" : @"失败（scheme 有效但系统拒绝）"]];
                });
            }];
            opened = YES;
            break;
        }
    }
    if (!opened) {
        // canOpenURL 需要在 LSApplicationQueriesSchemes 声明；未声明时不判定目标不存在。
        [self setStatus:@"服务启动完成 · 100%\n目标 scheme 未经 canOpenURL 验证，请在 Info.plist 声明后重试"];
        NSLog(@"[AXLaunch] canOpenURL 全部为 NO。bundle=%@ schemes=%@", AXTargetAppBundleID, candidates);
    }
}

- (void)kernelInitAction {
    [self setStatus:@"状态：内核初始化中…"];
    [[KernelBridge sharedBridge] initializeKernelWithCompletion:^(BOOL success, NSString *message) {
        [self setStatus:[NSString stringWithFormat:@"状态：%@\n%@", success ? @"内核就绪" : @"初始化失败", message ?: @""]];
    }];
}

- (void)localFloatAction {
    FloatingOverlay *overlay = [FloatingOverlay sharedOverlay];
    [overlay setCrossAppMode:NO];
    if ([overlay isVisible]) {
        [overlay hide];
        [self setStatus:@"状态：本机悬浮图标已隐藏"];
    } else {
        [overlay show];
        [self setStatus:[NSString stringWithFormat:@"状态：本机悬浮图标已显示\nwindowLevel=%.1f，仅本进程可见",
                         [overlay currentWindowLevel]]];
    }
    [self.localFloatButton setTitle:[overlay isVisible] ? @"隐藏本机悬浮图标" : @"显示本机悬浮图标"
                           forState:UIControlStateNormal];
}

- (void)crossAppAction {
    // 调试按钮：单独注入 HUD，不走完整启动流程。
    [self setStatus:@"状态：准备注入 SpringBoard…"];
    if (self.overlayInstalling) return;
    self.overlayInstalling = YES;
    CrossAppOverlayController *controller = [CrossAppOverlayController sharedController];
    NSError *error = nil;
    BOOL ok = [controller installCrossAppOverlayWithWindowLevel:10000000.0 error:&error];
    self.overlayInstalling = NO;
    if (!ok) {
        [self setStatus:[NSString stringWithFormat:@"状态：跨 App 注入未执行\n%@",
                         error.localizedDescription ?: @"未知错误"]];
        return;
    }
    [self setStatus:@"状态：跨 App 悬浮已提交到 SpringBoard\n切到任意 App 核对；syslog 看 SpringBoard[pid] 窗口打印"];
    [self startHIDChainForOverlay];

    // step19 测试钩子：AXDRAG=1 时延迟模拟一次拖动，验证 kcall moveOverlayToPoint 生效。
    const char *dragEnv = getenv("AXDRAG");
    if (dragEnv != NULL && strcmp(dragEnv, "1") == 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            CGPoint target = CGPointMake(90.0, 720.0);
            [[CrossAppOverlayController sharedController] requestOverlayMoveToPoint:target];
            [self setStatus:[NSString stringWithFormat:@"状态：拖动请求已投递\n目标 (%.0f, %.0f)",
                             target.x, target.y]];
        });
    }
}

// step19: 拖动垫 pan → kcall 实时移动 SpringBoard 悬浮球。
// 球的 frame 更新在 SpringBoard 主线程执行；这里只传目标圆心坐标。
- (void)handleDragPad:(UIPanGestureRecognizer *)gesture {
    CrossAppOverlayController *controller = [CrossAppOverlayController sharedController];
    CGPoint translation = [gesture translationInView:self.view];
    CGPoint center = [controller currentOverlayCenter];
    center.x += translation.x;
    center.y += translation.y;
    [gesture setTranslation:CGPointZero inView:self.view];

    [controller requestOverlayMoveToPoint:center];
    if (gesture.state == UIGestureRecognizerStateEnded) {
        [self setStatus:[NSString stringWithFormat:@"状态：跨 App 球移动请求已提交 (%.0f, %.0f)\n%@",
                         center.x, center.y,
                         controller.remoteMoveSuspended ? @"远程通道已熔断" : @"等待远程确认"]];
    }
}

@end
