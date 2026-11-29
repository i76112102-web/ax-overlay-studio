#import "AXSBHostProbe.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stddef.h>
#include <syslog.h>

@implementation AXSBHostProbe {
    BOOL _hostClassVisible;
    BOOL _registerSelectorVisible;
    BOOL _frameworkLoaded;
    NSFileHandle *_logHandle;
}

+ (instancetype)shared {
    static AXSBHostProbe *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [doc stringByAppendingPathComponent:@"vanta_probe.log"];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        _logHandle = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    return self;
}

- (BOOL)probeOnce {
    // 严格只读：只用 RTLD_NOLOAD 查询已加载状态，绝不 dlopen 加载 SpringBoard.framework。
    // 本工程反复出现锁屏/黑屏，禁止在 App 进程内触发 SpringBoard 类初始化副作用。
    void *handle = NULL;
    const char *candidates[] = {
        "/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoard",
        "/System/Library/PrivateFrameworks/SpringBoard.framework/SpringBoardUI",
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        handle = dlopen(candidates[i], RTLD_LAZY | RTLD_NOLOAD);
        if (handle) break;
    }
    _frameworkLoaded = (handle != NULL);

    // 2) Objective-C 类/选择器可见性。objc_getClass 对未加载类返回 Nil，不会崩溃。
    Class hostClass = objc_getClass("SBSAccessibilityWindowHostingController");
    _hostClassVisible = (hostClass != Nil);

    SEL regSel = sel_registerName("registerWindowWithContextID:atLevel:");
    BOOL hasSelector = NO;
    if (hostClass != Nil) {
        Method m = class_getInstanceMethod(hostClass, regSel);
        hasSelector = (m != NULL);
    } else {
        // 类不可见时，仍记录选择器是否能被注册（只说明运行时认识该签名字符串）。
        hasSelector = (regSel != NULL);
    }
    _registerSelectorVisible = hasSelector;

    NSString *reason = _frameworkLoaded ? @"symbol visibility only" : @"SpringBoard.framework not loadable in app sandbox";
    NSString *line = [NSString stringWithFormat:@"[AXSBPROBE] framework=%d hostClass=%d registerSel=%d step=read-only-probe reason=%@",
                      _frameworkLoaded ? 1 : 0,
                      _hostClassVisible ? 1 : 0,
                      _registerSelectorVisible ? 1 : 0,
                      reason];
    syslog(LOG_NOTICE, "%s", line.UTF8String ?: "");
    NSLog(@"%@", line);
    @try {
        [_logHandle seekToEndOfFile];
        NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
        [_logHandle writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
    } @catch (__unused NSException *e) {}

    return (_hostClassVisible && _registerSelectorVisible);
}

- (NSDictionary<NSString *, id> *)summary {
    return @{
        @"frameworkLoaded": @(_frameworkLoaded ? 1 : 0),
        @"hostClassVisible": @(_hostClassVisible ? 1 : 0),
        @"registerSelectorVisible": @(_registerSelectorVisible ? 1 : 0),
    };
}

@end
