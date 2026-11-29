//
//  HUDSpringBoard.m — the floating ball, living inside SpringBoard.
//
//  Built as HUDSpringBoard.dylib and injected with kxp_sb_inject(). Because the
//  window is created by SpringBoard, the window server composites it above
//  every foreground app; that is the whole difference from an in-app overlay.
//
//  Proof of load: /tmp/hud_sb_loaded (pid + timestamp). SpringBoard's sandbox
//  is dropped before the dlopen, so the write is expected to succeed.
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#define KXP_HUD_TAG 0x4B585048  /* 'KXPH' */

static UIWindow *gWindow;
static UIView   *gBall;
static UIView   *gPanel;
static BOOL      gInstalled;

#pragma mark - panel

@interface KXPPanelView : UIView
@end

@implementation KXPPanelView

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.92];
        self.layer.cornerRadius = 14;
        self.layer.borderWidth = 1;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 12, frame.size.width - 28, 20)];
        title.text = @"KXP HUD";
        title.textColor = UIColor.whiteColor;
        title.font = [UIFont boldSystemFontOfSize:15];
        [self addSubview:title];

        UILabel *body = [[UILabel alloc] initWithFrame:CGRectMake(14, 34, frame.size.width - 28, 44)];
        body.numberOfLines = 3;
        body.textColor = [UIColor colorWithWhite:1 alpha:0.75];
        body.font = [UIFont systemFontOfSize:11];
        body.text = [NSString stringWithFormat:@"SpringBoard 内运行\npid %d  uid %d\ndlopen 成功",
                     getpid(), getuid()];
        [self addSubview:body];
    }
    return self;
}

@end

#pragma mark - ball

@interface KXPBallView : UIView
@end

@implementation KXPBallView

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        CGFloat d = frame.size.width;
        self.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.82];
        self.layer.cornerRadius = d / 2.0;
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.45;
        self.layer.shadowRadius = 10;
        self.layer.shadowOffset = CGSizeMake(0, 3);

        UILabel *glyph = [[UILabel alloc] initWithFrame:self.bounds];
        glyph.text = @"V";
        glyph.textAlignment = NSTextAlignmentCenter;
        glyph.textColor = UIColor.whiteColor;
        glyph.font = [UIFont boldSystemFontOfSize:d * 0.42];
        glyph.userInteractionEnabled = NO;
        [self addSubview:glyph];

        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc]
                                    initWithTarget:self action:@selector(onPan:)]];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc]
                                    initWithTarget:self action:@selector(onTap:)]];
    }
    return self;
}

- (void)onPan:(UIPanGestureRecognizer *)g
{
    UIView *host = self.superview;
    if (!host) return;
    CGPoint t = [g translationInView:host];
    CGPoint c = self.center;
    c.x += t.x;
    c.y += t.y;
    [g setTranslation:CGPointZero inView:host];

    CGFloat r = self.bounds.size.width / 2.0;
    CGFloat inset = r + 6.0;
    c.x = MAX(inset, MIN(host.bounds.size.width - inset, c.x));
    c.y = MAX(inset + 40.0, MIN(host.bounds.size.height - inset - 30.0, c.y));
    self.center = c;

    if (g.state == UIGestureRecognizerStateEnded && gPanel) {
        [self placePanelNear:self.center];
    }
}

- (void)onTap:(UITapGestureRecognizer *)g
{
    if (g.state != UIGestureRecognizerStateEnded) return;
    UIView *host = self.superview;
    if (!host) return;

    if (!gPanel) {
        gPanel = [[KXPPanelView alloc] initWithFrame:CGRectMake(0, 0, 210, 92)];
        [host addSubview:gPanel];
    }
    gPanel.hidden = !gPanel.hidden;
    if (!gPanel.hidden) [self placePanelNear:self.center];
}

- (void)placePanelNear:(CGPoint)center
{
    UIView *host = self.superview;
    if (!host || !gPanel) return;
    CGSize s = gPanel.bounds.size;
    CGSize h = host.bounds.size;
    CGFloat x = center.x + 40 + s.width > h.width ? center.x - s.width - 12 : center.x + 40;
    CGFloat y = MIN(MAX(60.0, center.y - s.height / 2), h.height - s.height - 40);
    gPanel.frame = CGRectMake(MAX(6.0, x), y, s.width, s.height);
}

@end

#pragma mark - install

static UIWindowScene *kxp_active_scene(void)
{
    UIApplication *app = [UIApplication sharedApplication];
    UIWindowScene *any = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (!any) any = ws;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
    }
    return any;
}

static void kxp_install(void)
{
    if (gInstalled) return;
    if (gWindow) return;

    UIWindowScene *scene = kxp_active_scene();
    CGRect bounds = UIScreen.mainScreen.bounds;

    if (scene) {
        gWindow = [[UIWindow alloc] initWithWindowScene:scene];
        gWindow.frame = bounds;
    } else {
        gWindow = [[UIWindow alloc] initWithFrame:bounds];
    }
    if (!gWindow) return;

    gWindow.windowLevel = UIWindowLevelAlert + 1000.0;
    gWindow.backgroundColor = UIColor.clearColor;
    gWindow.rootViewController = [[UIViewController alloc] init];
    gWindow.rootViewController.view.backgroundColor = UIColor.clearColor;
    gWindow.tag = KXP_HUD_TAG;
    gWindow.hidden = NO;
    gWindow.userInteractionEnabled = YES;

    CGFloat d = 56.0;
    CGRect f = CGRectMake(bounds.size.width - d - 18.0,
                          bounds.size.height * 0.62, d, d);
    gBall = [[KXPBallView alloc] initWithFrame:f];
    [gWindow.rootViewController.view addSubview:gBall];

    gInstalled = YES;
    NSLog(@"[KXP-HUD] ball installed pid=%d level=%.0f scene=%@",
          getpid(), gWindow.windowLevel, scene ? @"yes" : @"nil");
}

__attribute__((constructor))
static void kxp_hud_load(void)
{
    @autoreleasepool {
        NSString *mark = [NSString stringWithFormat:
                          @"pid=%d uid=%d ts=%.0f\n",
                          getpid(), getuid(), [NSDate date].timeIntervalSince1970];
        [mark writeToFile:@"/tmp/hud_sb_loaded"
               atomically:YES
                 encoding:NSUTF8StringEncoding
                    error:NULL];

        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                kxp_install();
                /* SpringBoard may not have a scene yet at load time */
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try { kxp_install(); } @catch (NSException *e) {
                        NSLog(@"[KXP-HUD] retry threw: %@", e);
                    }
                });
            } @catch (NSException *e) {
                NSLog(@"[KXP-HUD] install threw: %@", e);
            }
        });
    }
}
