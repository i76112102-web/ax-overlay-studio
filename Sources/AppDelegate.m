#import "AppDelegate.h"
#import "ViewController.h"
#import "CrossAppOverlayController.h"
#import "KernelPrimitives.h"
#import <UIKit/UIKit.h>
#import <syslog.h>
#import <stdarg.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static void AXAppLifeLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    syslog(LOG_NOTICE, "[AXTEARDOWN] %s", line.UTF8String ?: "");
}

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // 防止自动化验证期间系统空闲定时器锁屏（idleTimerDidExpire）。
    // 前台期间保持唤醒；红球由 SpringBoard 承载，切到其它 App 后不受本 App 影响。
    application.idleTimerDisabled = YES;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    ViewController *root = [[ViewController alloc] init];
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];

    // 内核底座自检开关：AXKSELFTEST=1 时后台跑全链，结果落 Documents/kbase_selftest.log。
    // 拉取：xcrun devicectl ... 或 pymobiledevice3 取 App 容器 Documents 目录。
    const char *kselftest = getenv("AXKSELFTEST");
    if (kselftest != NULL && strcmp(kselftest, "1") == 0) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                  NSUserDomainMask, YES) firstObject];
            NSString *path = [docs stringByAppendingPathComponent:@"kbase_selftest.log"];
            syslog(LOG_NOTICE, "[KP] selftest start path=%s", path.UTF8String);
            [[KernelPrimitives shared] runSelfTestToPath:path
                                             completion:^(BOOL ok, NSString *summary) {
                syslog(LOG_NOTICE, "[KP] selftest done ok=%d %s", ok, summary.UTF8String ?: "");
            }];
        });
    }
    return YES;
}

- (void)applicationWillResignActive:(UIApplication *)application {
    // 切到其它 App：保留红球（跨 App 悬浮核心需求），也保留 RemoteCall，
    // 这样杀掉 App 时还能用它把红球 setHidden。
    AXAppLifeLog(@"applicationWillResignActive ENTER");
    self.window.hidden = YES;
    AXAppLifeLog(@"applicationWillResignActive EXIT hidden=YES");
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    AXAppLifeLog(@"applicationWillEnterForeground ENTER");
    self.window.hidden = NO;
    AXAppLifeLog(@"applicationWillEnterForeground EXIT hidden=NO");
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    AXAppLifeLog(@"applicationDidEnterBackground ENTER (no teardown performed)");
}

- (void)applicationWillTerminate:(UIApplication *)application {
    // 上划杀掉 App：先移除红球，再安全销毁 RemoteCall。
    // 顺序不能反：RemoteCall 销毁后就没有通道隐藏 SpringBoard 里的窗口了。
    // 同时避免 trojan 线程返回 FAKE_LR_TROJAN(0x401) 打崩 SpringBoard → 锁屏。
    AXAppLifeLog(@"applicationWillTerminate ENTER pid=%d", getpid());
    AXAppLifeLog(@"applicationWillTerminate BEFORE removeCrossAppOverlayAndTeardown");
    [[CrossAppOverlayController sharedController] removeCrossAppOverlayAndTeardown];
    AXAppLifeLog(@"applicationWillTerminate AFTER removeCrossAppOverlayAndTeardown");
}

@end
