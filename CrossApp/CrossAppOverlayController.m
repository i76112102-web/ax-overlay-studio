#import "CrossAppOverlayController.h"
#import "RemoteCall.h"
#import "privateapi.h"
#import "AXHIDTouchManager.h"
#import "SBCBCode.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <pthread.h>
#import <mach/mach.h>
#import <sys/mman.h>
#import <string.h>
#import <sys/sysctl.h>
#import <stdio.h>
#import <stdlib.h>
#import <math.h>
#import <syslog.h>
#import <stdarg.h>

/* iOS SDK does not ship libproc.h; these symbols live in libSystem. */
#ifndef PROC_ALLPIDS
#define PROC_ALLPIDS 0
#endif
#ifndef MAXCOMLEN
#define MAXCOMLEN 16
#endif
extern int proc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize);
extern int proc_name(int pid, void *buffer, int buffersize);

// arm64e 去 PAC：shared cache 符号在本地/远程同址，去掉签名位后可直接写入远程机器码。
extern uint64_t nativestrip(uint64_t address);
// arm64e 加 PAC：按目标进程（SpringBoard）的 A-key 给 callback 指针签名。
extern uint64_t remotepac(uint64_t remotethread, uint64_t address, uint64_t modifier);

// 用户态 pid 枚举诊断（显示在状态栏）
char g_axp_pid_diag[256] = {0};

// 退出链路专用 syslog 标签：dvt oslog 可直接过滤 [AXTEARDOWN]。
static void AXTeardownLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    const char *utf8 = line.UTF8String ?: "";
    syslog(LOG_NOTICE, "[AXTEARDOWN] %s", utf8);
}

// step28: CONTROL 面板阶段日志，dvt oslog 可直接过滤 [AXPANEL]。
static void AXPanelLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    syslog(LOG_NOTICE, "[AXPANEL] %s", line.UTF8String ?: "");
}

// AXStepLog 定义在本文件较靠后位置，先声明避免隐式声明。
static void AXStepLog(NSString *fmt, ...);

// 只做只读用户态枚举，不修改 g_axp_pid_diag / RemoteCall override。
static pid_t AXTeardownCurrentSpringBoardPID(void) {
    char nm[64] = {0};
    pid_t sbPid = -1;
    int pids[4096] = {0};
    int pcount = proc_listpids(PROC_ALLPIDS, 0, pids, (int)sizeof(pids));
    for (int i = 0; pcount > 0 && i < pcount; i++) {
        if (pids[i] <= 0) continue;
        memset(nm, 0, sizeof(nm));
        if (proc_name(pids[i], nm, sizeof(nm)) <= 0) continue;
        if (strcmp(nm, "SpringBoard") == 0) { sbPid = (pid_t)pids[i]; break; }
    }
    if (sbPid <= 0) {
        for (int pid = 1; pid < 1000; pid++) {
            memset(nm, 0, sizeof(nm));
            if (proc_name(pid, nm, sizeof(nm)) > 0 && strcmp(nm, "SpringBoard") == 0) {
                sbPid = (pid_t)pid;
                break;
            }
        }
    }
    return sbPid;
}

NSString *const CrossAppErrorDomain = @"CrossAppErrorDomain";

// ARM_THREAD_STATE64 = 6，与 lara TaskRop/RemoteCall.h 的 arm_thread_state64_internal 对齐。
#ifndef ARM_THREAD_STATE64
#define ARM_THREAD_STATE64 6
#endif

typedef struct {
    uint64_t __x[29];
    uint64_t __fp;
    uint64_t __lr;
    uint64_t __sp;
    uint64_t __pc;
    uint32_t __cpsr;
    uint32_t __flags;
} axp_thread_state64;

typedef void *(*axp_pthread_create_suspended_fn)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
typedef mach_port_t (*axp_pthread_mach_thread_fn)(pthread_t);

static void *axp_suspended_worker(void *arg) {
    (void)arg;
    return NULL;
}

@interface CrossAppOverlayController ()
@property (nonatomic, assign) CrossAppRemoteVTable vtable;
@property (nonatomic, assign) void *remoteContext;
@property (nonatomic, assign) BOOL vtableBound;
@property (nonatomic, assign) uint64_t remoteWindowAddress;
@property (nonatomic, strong) id laraRemoteCall;   // RemoteCall 实例，强持有
@property (nonatomic, assign) uint64_t remoteBubbleView;
@property (nonatomic, assign) CGPoint bubbleCenter;   // step19: 当前球中心（本地缓存）
// step19: NSInvocation 复用所需的远程 selector / class 缓存
@property (nonatomic, assign) uint64_t axSelSigFor;
@property (nonatomic, assign) uint64_t axSelInvWithSig;
@property (nonatomic, assign) uint64_t axSelSetSelector;
@property (nonatomic, assign) uint64_t axSelSetArg;
@property (nonatomic, assign) uint64_t axSelInvokeTarget;
@property (nonatomic, assign) uint64_t axSelPerform;
@property (nonatomic, assign) uint64_t axClsNSInvocation;
// step28: 面板建树复用的远程类/selector 缓存
@property (nonatomic, assign) uint64_t axSelGetReturn;
@property (nonatomic, assign) uint64_t axClsNSString;
@property (nonatomic, assign) uint64_t axClsCALayer;
@property (nonatomic, assign) uint64_t axClsCATextLayer;
@property (nonatomic, assign) uint64_t axClsUIColor;
@property (nonatomic, assign) uint64_t axSelStringUTF8;
@property (nonatomic, assign) uint64_t axSelAllocInit;
@property (nonatomic, assign) uint64_t axPanelWindow;
@property (nonatomic, assign) uint64_t axPanelRootLayer;
@property (nonatomic, assign) BOOL axPanelVisible;
@property (nonatomic, assign) BOOL axPanelInstalled;
// step29: 红球视觉层。面板链路已验证的 CALayer/CATextLayer 原语，失败一律降级回纯色球。
@property (nonatomic, assign) uint64_t axBallDecorRoot;
@property (nonatomic, assign) BOOL axBallDecorated;
// step30: 拖动链路去阻塞化。RemoteCall 只在串行队列上跑，主线程永不做远程调用。
@property (nonatomic, strong) dispatch_queue_t axRemoteQueue;
@property (nonatomic, assign) CGPoint axPendingMoveCenter;
@property (nonatomic, assign) BOOL axMoveScheduled;
@property (nonatomic, assign) NSUInteger axMoveAppliedCount;
@property (nonatomic, assign) uint64_t axSelSetFrame;
@property (nonatomic, assign) CGSize axScreenPtSize;
@property (nonatomic, assign, readwrite) BOOL remoteMoveSuspended;
// step39: SpringBoard scoped callback 状态
@property (nonatomic, assign, readwrite) BOOL springBoardHIDCallbackInstalled;
@property (nonatomic, assign) uint64_t sbcbRemoteCode;      // SpringBoard RWX 页地址
@property (nonatomic, assign) uint64_t sbcbRemoteBuffer;    // SpringBoard 共享 buffer 地址
@property (nonatomic, strong) dispatch_source_t sbcbPollTimer;
@property (nonatomic, assign) uint64_t sbcbLastKind;
@property (nonatomic, assign) uint64_t sbcbLastSeq;
- (void)ax_decorateBubbleOnLayer:(uint64_t)winLayer window:(uint64_t)win;
@end

@implementation CrossAppOverlayController

+ (instancetype)sharedController {
    static dispatch_once_t onceToken;
    static CrossAppOverlayController *controller = nil;
    dispatch_once(&onceToken, ^{
        controller = [[CrossAppOverlayController alloc] init];
    });
    return controller;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        memset(&_vtable, 0, sizeof(_vtable));
        _vtableBound = NO;
        _remoteWindowAddress = 0;
        _remoteBubbleView = 0;
        // 默认放在左侧，避开 iPhone 右侧电源键（y≈250–350 与旧球心 y=310 完全重叠，
        // 右手点球时虎口压到电源键会直接熄屏）。AXBALLX/AXBALLY 可覆盖，便于现场调位。
        CGFloat bx = 70, by = 310;
        const char *ex = getenv("AXBALLX"), *ey = getenv("AXBALLY");
        if (ex) { CGFloat v = (CGFloat)atof(ex); if (isfinite(v)) bx = v; }
        if (ey) { CGFloat v = (CGFloat)atof(ey); if (isfinite(v)) by = v; }
        _bubbleCenter = CGPointMake(bx, by);
        _axRemoteQueue = dispatch_queue_create("com.yourteam.axoverlay.remote", DISPATCH_QUEUE_SERIAL);
        _axScreenPtSize = CGSizeMake(393.0, 852.0);
    }
    return self;
}

- (void)bindRemoteVTable:(CrossAppRemoteVTable)vtable context:(void *)context {
    _vtable = vtable;
    _remoteContext = context;
    _vtableBound = (vtable.remoteCall != NULL && vtable.findSymbol != NULL &&
                    vtable.remoteAllocate != NULL && vtable.remoteWrite != NULL);
}

- (BOOL)isRemoteReady {
    return self.vtableBound;
}

- (NSArray<NSString *> *)callSequence {
    return @[
        @"dlsym(RTLD_NEXT, \"pthread_create_suspended_np\")",
        @"pthread_create_suspended_np",
        @"pthread_mach_thread_np",
        @"thread_get_state(flavor=ARM_THREAD_STATE64=6)",
        @"thread_set_state(__pc -> PAC braa gadget)",
        @"pthread_cancel",
        @"remote: sel_registerName(\"alloc\")",
        @"remote: objc_getClass(\"UIWindow\")",
        @"remote: objc_msgSend(initWithFrame:)",
        @"remote: objc_msgSend(setWindowLevel: 10000000.0)",
        @"remote: objc_msgSend(makeKeyAndVisible)"
    ];
}

static NSError *CrossAppError(CrossAppErrorCode code, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [NSError errorWithDomain:CrossAppErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

// 阶段 1：本进程内走一遍 AX 的 suspended-thread API 序列，确认所有符号齐备。
// 这一段不触碰内核，仅做能力探测与参数校验，任何一步失败都返回结构化错误。
- (BOOL)probeLocalSuspendedThreadSequenceWithError:(NSError **)error {
    void *handle = RTLD_NEXT;
    void *createSym = dlsym(handle, "pthread_create_suspended_np");
    void *machThreadSym = dlsym(handle, "pthread_mach_thread_np");
    if (createSym == NULL || machThreadSym == NULL) {
        createSym = dlsym(RTLD_DEFAULT, "pthread_create_suspended_np");
        machThreadSym = dlsym(RTLD_DEFAULT, "pthread_mach_thread_np");
    }
    if (createSym == NULL || machThreadSym == NULL) {
        if (error) {
            *error = CrossAppError(CrossAppErrorDlsymFailed,
                                   @"dlsym(RTLD_NEXT) 缺少 pthread_create_suspended_np=%d pthread_mach_thread_np=%d",
                                   createSym != NULL, machThreadSym != NULL);
        }
        return NO;
    }

    axp_pthread_create_suspended_fn createFn = (axp_pthread_create_suspended_fn)createSym;
    axp_pthread_mach_thread_fn machThreadFn = (axp_pthread_mach_thread_fn)machThreadSym;

    pthread_t thread = 0;
    int createResult = createFn(&thread, NULL, axp_suspended_worker, NULL);
    if (createResult != 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadCreate,
                                   @"pthread_create_suspended_np 返回 %d", createResult);
        }
        return NO;
    }

    mach_port_t machThread = machThreadFn(thread);
    if (machThread == MACH_PORT_NULL) {
        pthread_cancel(thread);
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadCreate, @"pthread_mach_thread_np 返回 MACH_PORT_NULL");
        }
        return NO;
    }

    axp_thread_state64 state;
    memset(&state, 0, sizeof(state));
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(machThread, ARM_THREAD_STATE64,
                                        (thread_state_t)&state, &count);
    if (kr != KERN_SUCCESS) {
        pthread_cancel(thread);
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadGetState,
                                   @"thread_get_state(flavor=6) 返回 0x%x", kr);
        }
        return NO;
    }

    // 只验证 set_state 通道可用；PC 保持原值，不在本进程改执行流。
    kr = thread_set_state(machThread, ARM_THREAD_STATE64,
                          (thread_state_t)&state, count);
    if (kr != KERN_SUCCESS) {
        pthread_cancel(thread);
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadSetState,
                                   @"thread_set_state(flavor=6) 返回 0x%x", kr);
        }
        return NO;
    }

    pthread_cancel(thread);
    return YES;
}

// 阶段 2：远程调用封装。所有远程执行通过 vtable；未绑定返回结构化错误。
- (uint64_t)remoteCallFunction:(uint64_t)functionPointer
                          args:(uint64_t *)args
                     argCount:(uint32_t)argCount
                         error:(NSError **)error {
    if (!self.vtableBound || self.vtable.remoteCall == NULL) {
        if (error) {
            *error = CrossAppError(CrossAppErrorUnavailable,
                                   @"remote vtable 未绑定；在 Mac 工程里接入 lara TaskRop/RemoteCall.m");
        }
        return 0;
    }
    char errBuf[256] = {0};
    uint64_t result = self.vtable.remoteCall(self.remoteContext, functionPointer,
                                             args, argCount, errBuf, sizeof(errBuf));
    if (errBuf[0] != '\0') {
        if (error) {
            *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"%s", errBuf);
        }
        return 0;
    }
    return result;
}

- (uint64_t)remoteFindSymbol:(const char *)imageName symbol:(const char *)symbolName error:(NSError **)error {
    if (!self.vtableBound || self.vtable.findSymbol == NULL) {
        if (error) {
            *error = CrossAppError(CrossAppErrorUnavailable, @"remote findSymbol 未绑定");
        }
        return 0;
    }
    uint64_t address = self.vtable.findSymbol(self.remoteContext, imageName, symbolName);
    if (address == 0 && error) {
        *error = CrossAppError(CrossAppErrorRemoteCallFailed,
                               @"远程镜像 %s 找不到符号 %s", imageName, symbolName);
    }
    return address;
}

- (BOOL)bindLaraRemoteCallForSpringBoardWithError:(NSError **)error {
    // 用户态拿 SpringBoard pid，三路兜底；自签沙盒下 proc_listpids 可能被限制。
    pid_t sbPid = -1;
    char nm[64] = {0};

    // 路线 1：proc_listpids + proc_name
    int pids[4096] = {0};
    int pcount = proc_listpids(PROC_ALLPIDS, 0, pids, (int)sizeof(pids));
    for (int i = 0; pcount > 0 && i < pcount; i++) {
        if (pids[i] <= 0) continue;
        memset(nm, 0, sizeof(nm));
        if (proc_name(pids[i], nm, sizeof(nm)) <= 0) continue;
        if (strcmp(nm, "SpringBoard") == 0) { sbPid = (pid_t)pids[i]; break; }
    }
    snprintf(g_axp_pid_diag, sizeof(g_axp_pid_diag), "listpids n=%d sb=%d", pcount, sbPid);

    // 路线 2：sysctl(KERN_PROC_ALL)
    if (sbPid <= 0) {
        int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
        size_t sz = 0;
        if (sysctl(mib, 3, NULL, &sz, NULL, 0) == 0 && sz > 0) {
            struct kinfo_proc *procs = (struct kinfo_proc *)malloc(sz);
            if (procs) {
                size_t sz2 = sz;
                if (sysctl(mib, 3, procs, &sz2, NULL, 0) == 0) {
                    int cnt = (int)(sz2 / sizeof(struct kinfo_proc));
                    for (int i = 0; i < cnt; i++) {
                        memset(nm, 0, sizeof(nm));
                        proc_name(procs[i].kp_proc.p_pid, nm, sizeof(nm));
                        if (strcasecmp(nm, "SpringBoard") == 0) { sbPid = procs[i].kp_proc.p_pid; break; }
                    }
                }
                free(procs);
            }
        }
        snprintf(g_axp_pid_diag, sizeof(g_axp_pid_diag), "sysctl sb=%d", sbPid);
    }

    // 路线 3：直接扫常见 pid 区间（SpringBoard 通常 pid < 500）
    if (sbPid <= 0) {
        for (int pid = 1; pid < 1000; pid++) {
            memset(nm, 0, sizeof(nm));
            if (proc_name(pid, nm, sizeof(nm)) > 0 && strcmp(nm, "SpringBoard") == 0) {
                sbPid = pid; break;
            }
        }
        snprintf(g_axp_pid_diag, sizeof(g_axp_pid_diag), "brute sb=%d", sbPid);
    }

    printf("(crossapp) SpringBoard pid (userspace) = %d [%s]\n", sbPid, g_axp_pid_diag);
    // 内核按名扫描 proc_find_named_from_self 在 iOS 18.1/A17 上对 SpringBoard 失准；
    // 用户态枚举到的 pid 通过 override 直接走 proc_find_pid_from_self，更可靠。
    if (sbPid > 0) {
        [RemoteCall setTargetPidOverride:sbPid];
    }

    // 必须在 ds_run() 成功之后调用；RemoteCall 依赖内核 R/W 拿目标 task port。
    RemoteCall *rc = [[RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:NO];
    if (rc == nil) {
        NSString *detail = [RemoteCall lastInitError] ?: @"RemoteCall(SpringBoard) 返回 nil";
        NSString *pidInfo = [NSString stringWithUTF8String:g_axp_pid_diag] ?: @"";
        if (error) {
            *error = CrossAppError(CrossAppErrorSpringBoardAbsent, @"%@ [%@]", detail, pidInfo);
        }
        return NO;
    }
    self.laraRemoteCall = rc;
    return YES;
}

- (BOOL)installLaraSpringBoardOverlayWithWindowLevel:(double)windowLevel error:(NSError **)error {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    // step20: 野生 window 的持久标识。App 重启后 self.remoteBubbleView 归零，
    // 靠 tag 遍历 SpringBoard.windows 清掉上一轮遗留的球，避免累积多个红球。
    const uint64_t AX_BALL_TAG = 0x585850; // 'AXP'
    if (proc == nil) {
        if (error) *error = CrossAppError(CrossAppErrorBackendNotReady,
                                          @"RemoteCall 未绑定；先调用 bindLaraRemoteCallForSpringBoardWithError:");
        return NO;
    }

    // step8 实测链（AXAUTO 真机验证）：
    //   step7 init via performSelectorOnMainThread 成功；trojan 线程 remote_setCGRect(setFrame:)
    //   崩在 objc_unsafeClaimAutoreleasedReturnValue → 0x401(FAKE_LR_TROJAN)。
    //   根因：SpringBoard 的 objc 返回优化会消费 fake LR=0x401。任何可能走 objc 返回优化的
    //   selector 都必须派发到主线程；performSelectorOnMainThread 只支持单 id 参数。
    // 规避：改用 UIWindow（initWithWindowScene: 单对象参数、默认全屏，无需 setFrame），
    //   alloc 用 objc_alloc(C 函数)，init/makeKeyAndVisible 全部 performSelector 主线程。
    uint64_t clsUIApplication = remote_getClass(proc, "UIApplication");
    uint64_t clsUIWindow      = remote_getClass(proc, "UIWindow");
    if (clsUIApplication == 0 || clsUIWindow == 0) {
        if (error) *error = CrossAppError(CrossAppErrorWindowFailed,
                                          @"SpringBoard 内解析 UIApplication/UIWindow 失败");
        return NO;
    }

    uint64_t selSharedApp   = remote_sel(proc, "sharedApplication");
    uint64_t selKeyWindow   = remote_sel(proc, "keyWindow");
    uint64_t selScene       = remote_sel(proc, "windowScene");
    uint64_t selPerform     = remote_sel(proc, "performSelectorOnMainThread:withObject:waitUntilDone:");
    uint64_t selInitScene   = remote_sel(proc, "initWithWindowScene:");
    uint64_t selMakeVisible = remote_sel(proc, "makeKeyAndVisible");

    uint64_t app = remote_msg(proc, clsUIApplication, selSharedApp, 0, 0, 0, 0);
    if (app == 0) {
        if (error) *error = CrossAppError(CrossAppErrorWindowFailed, @"SpringBoard sharedApplication=0");
        return NO;
    }
    uint64_t keyWin = remote_msg(proc, app, selKeyWindow, 0, 0, 0, 0);
    uint64_t scene = keyWin ? remote_msg(proc, keyWin, selScene, 0, 0, 0, 0) : 0;

    // 旧清理仅处理本实例引用；跨实例遗留 window 由下方 tag 遍历统一清除。
    if (self.remoteBubbleView != 0) {
        uint64_t selRemove = remote_sel(proc, "removeFromSuperview");
        remote_msg(proc, self.remoteBubbleView, selPerform, selRemove, 0, 1, 0);
        self.remoteBubbleView = 0;
    }

    uint64_t win = RemoteArbCall(proc, objc_alloc, clsUIWindow);
    if (win == 0) {
        if (error) *error = CrossAppError(CrossAppErrorWindowFailed, @"SpringBoard objc_alloc(UIWindow)=0");
        return NO;
    }

    // initWithWindowScene: 单对象参数，主线程执行。scene 为 0 时回退 init。
    if (scene != 0) {
        remote_msg(proc, win, selPerform, selInitScene, scene, 1, 0);
    } else {
        uint64_t selInit = remote_sel(proc, "init");
        remote_msg(proc, win, selPerform, selInit, 0, 1, 0);
    }
    // step11: performSelectorOnMainThread 只能传对象，无法传 double(windowLevel)/CGRect(frame)。
    //   用 NSInvocation 在 trojan 线程编码标量/结构体参数，invokeWithTarget: 派发到主线程执行，
    //   目标 setter（setWindowLevel:/setFrame:/setBackgroundColor:）全部落在 SpringBoard 主线程，
    //   彻底绕开 CA_ASSERT 与 objc_unsafeClaim 消费 fake LR=0x401 的问题。
    uint64_t clsNSInvocation = remote_getClass(proc, "NSInvocation");
    uint64_t clsUIColor      = remote_getClass(proc, "UIColor");
    uint64_t selSigFor       = remote_sel(proc, "methodSignatureForSelector:");
    uint64_t selInvWithSig   = remote_sel(proc, "invocationWithMethodSignature:");
    uint64_t selSetSelector  = remote_sel(proc, "setSelector:");
    uint64_t selSetArg       = remote_sel(proc, "setArgument:atIndex:");
    uint64_t selInvokeTarget = remote_sel(proc, "invokeWithTarget:");
    uint64_t selGetReturn    = remote_sel(proc, "getReturnValue:");
    if (clsNSInvocation == 0) {
        if (error) *error = CrossAppError(CrossAppErrorWindowFailed, @"NSInvocation class=0");
        return NO;
    }
    // step19: 缓存到实例变量，供 moveOverlayToPoint: 复用同一套 NSInvocation 机制。
    self.axSelSigFor = selSigFor;
    self.axSelInvWithSig = selInvWithSig;
    self.axSelSetSelector = selSetSelector;
    self.axSelSetArg = selSetArg;
    self.axSelInvokeTarget = selInvokeTarget;
    self.axSelPerform = selPerform;
    self.axClsNSInvocation = clsNSInvocation;
    self.axSelGetReturn = selGetReturn;
    // step30: setFrame: 每次 move 都 remote_sel 会在远端重复分配字符串，120Hz 下直接堆爆。
    // 这里一次解析，后面全部复用。屏幕尺寸也在主线程取一次，避免 HID/队列线程碰 UIKit。
    self.axSelSetFrame = remote_sel(proc, "setFrame:");
    self.axScreenPtSize = [UIScreen mainScreen].bounds.size;

    // 辅助：构造 invocation 并主线程 invokeWithTarget:。argPtr/argSize 为 nil/0 表示无参数。
    // 参数本身是普通指针/整数，setArgument:atIndex: 是纯结构体拷贝，trojan 线程安全。
    // step18: 支持指定 target（win / win.layer 等）。
    uint64_t (^invokeSetterOn)(uint64_t, const char *, void *, size_t) = ^uint64_t(uint64_t target, const char *selName, void *argPtr, size_t argSize) {
        uint64_t targetSel = remote_sel(proc, selName);
        AXStepLog(@"%s targetSel=%llu", selName, targetSel);
        if (targetSel == 0) return 0;
        uint64_t sig = remote_msg(proc, target, selSigFor, targetSel, 0, 0, 0);
        AXStepLog(@"%s sig=%llu", selName, sig);
        if (sig == 0) return 0;
        uint64_t inv = remote_msg(proc, clsNSInvocation, selInvWithSig, sig, 0, 0, 0);
        AXStepLog(@"%s inv=%llu", selName, inv);
        if (inv == 0) return 0;
        remote_msg(proc, inv, selSetSelector, targetSel, 0, 0, 0);
        AXStepLog(@"%s setSelector done inv=%llu", selName, inv);
        if (argPtr != NULL && argSize > 0) {
            BOOL wrote = [proc remote_write:proc.trojanMem from:argPtr size:argSize];
            uint64_t check = [proc remoteRead64From:proc.trojanMem];
            AXStepLog(@"%s wrote=%d argSize=%zu trojanMem=%llu val=%llu", selName, wrote, argSize, proc.trojanMem, check);
            remote_msg(proc, inv, selSetArg, proc.trojanMem, 2, 0, 0);
            AXStepLog(@"%s setArg done", selName);
        }
        // invokeWithTarget: 单对象参数，主线程执行目标 setter。
        AXStepLog(@"%s invoking target=%llu perform=%llu invokeSel=%llu", selName, target, selPerform, selInvokeTarget);
        // step16: 恢复同步派发（waitUntilDone=1）。step15 的"死锁"假设是错的：
        //   SpringBoard-2026-11-27-231618.ips 铁证 = setFrame: 之后 trojan 线程上
        //   +[UIColor redColor] 对象返回触发 objc_retainAutoreleaseReturnValue，
        //   消费 fake LR=0x401 → EXC_BAD_ACCESS。不是死锁，是崩溃。
        //   同步派发保证 4 个 setter 顺序执行、可诊断。
        remote_msg(proc, inv, selPerform, selInvokeTarget, target, 1, 0);
        AXStepLog(@"%s invoked(sync) done", selName);
        return inv;
    };
    uint64_t (^invokeSetter)(const char *, void *, size_t) = ^uint64_t(const char *selName, void *argPtr, size_t argSize) {
        return invokeSetterOn(win, selName, argPtr, argSize);
    };

    // 1) 悬浮球 frame 60x60，左侧中部吸边（避开右侧电源键）。CGRect 走 setArgument 结构体拷贝。
    //    位置由 bubbleCenter 派生，AXBALLX/AXBALLY 已在 init 中生效。
    CGFloat bs = 60.0;
    CGRect bubbleFrame = CGRectMake(self.bubbleCenter.x - bs/2.0,
                                    self.bubbleCenter.y - bs/2.0, bs, bs);
    invokeSetter("setFrame:", &bubbleFrame, sizeof(bubbleFrame));
    // step20: 打持久 tag，供下次 install 遍历清理。
    uint64_t tagVal = AX_BALL_TAG;
    invokeSetter("setTag:", &tagVal, sizeof(tagVal));

    // step27: 让红球窗口本身接收全局触摸。普通野生 UIWindow 默认 hitTest 不参与 SpringBoard 事件链，
    // 参考 AX 的 HID 全局坐标方案时仍需要窗口层 userInteractionEnabled=YES + opaque=NO。
    BOOL interactive = YES;
    invokeSetter("setUserInteractionEnabled:", &interactive, sizeof(interactive));
    BOOL opaque = NO;
    invokeSetter("setOpaque:", &opaque, sizeof(opaque));

    // step17: 主线程执行返回对象的 selector（如 +redColor），用 getReturnValue: 纯内存拷贝读回，
    //   彻底绕开 trojan 线程 objc_retainAutoreleaseReturnValue 消费 fake LR=0x401 的崩溃链。
    uint64_t (^invokeObjectGetter)(const char *, uint64_t) = ^uint64_t(const char *selName, uint64_t target) {
        uint64_t targetSel = remote_sel(proc, selName);
        AXStepLog(@"get %s targetSel=%llu", selName, targetSel);
        if (targetSel == 0) return 0;
        uint64_t sig = remote_msg(proc, target, selSigFor, targetSel, 0, 0, 0);
        if (sig == 0) return 0;
        uint64_t inv = remote_msg(proc, clsNSInvocation, selInvWithSig, sig, 0, 0, 0);
        if (inv == 0) return 0;
        remote_msg(proc, inv, selSetSelector, targetSel, 0, 0, 0);
        // invokeWithTarget: 主线程同步执行 getter，返回对象落在 invocation 的 return buffer。
        remote_msg(proc, inv, selPerform, selInvokeTarget, target, 1, 0);
        AXStepLog(@"get %s invoked done", selName);
        // getReturnValue: 是纯 memcpy，trojan 线程安全，不会触发 objc 返回优化。
        remote_msg(proc, inv, selGetReturn, proc.trojanMem, 0, 0, 0);
        uint64_t ret = [proc remoteRead64From:proc.trojanMem];
        AXStepLog(@"get %s ret=%llu", selName, ret);
        return ret;
    };

    // 2) 主线程取 UIColor redColor，设为窗口背景，验证真正可见的跨 App 悬浮。
    uint64_t redColor = invokeObjectGetter("redColor", clsUIColor);
    if (redColor != 0) invokeSetter("setBackgroundColor:", &redColor, sizeof(redColor));

    // step18: 主线程取 win.layer，设 cornerRadius + masksToBounds 把方块切成圆形悬浮球。
    uint64_t winLayer = invokeObjectGetter("layer", win);
    AXStepLog(@"winLayer=%llu", winLayer);
    if (winLayer != 0) {
        CGFloat radius = 30.0;
        invokeSetterOn(winLayer, "setCornerRadius:", &radius, sizeof(radius));
        BOOL masks = YES;
        invokeSetterOn(winLayer, "setMasksToBounds:", &masks, sizeof(masks));
        // step29: 叠加描边/高光/AX 符号。失败自动降级回纯色球，不影响显示链路。
        [self ax_decorateBubbleOnLayer:winLayer window:win];
    }

    // 3) windowLevel = 10000000（AX 实测值），double 走 setArgument 8 字节。
    double level = windowLevel;
    invokeSetter("setWindowLevel:", &level, sizeof(level));

    // step12: makeKeyAndVisible 会抢占 SpringBoard 的 keyWindow，
    //   触发 SBCoverSheetDisableIdleTimerForGestureInProgress → CoverSheet/锁屏面板
    //   （22:50:43 syslog 铁证：BiometricEvent value:3 + SleepLockScreen 激活）。
    //   改用 setHidden:NO 让窗口参与合成显示，但不夺 keyWindow，不会拉下锁屏。
    //   BOOL 参数经 NSInvocation setArgument: 编码（走方法签名 char 类型），主线程 invoke。
    BOOL shown = NO;
    // step36 对照实验：AXBALLHIDDEN=1 时不显示窗口（保持 hidden=YES），
    // 用于判定"HID 回调静默"是否由 SpringBoard 窗口变为可见触发（焦点/合成层变化），
    // 而不是由 RemoteCall 活动本身触发。
    const char *hiddenEnv = getenv("AXBALLHIDDEN");
    if (hiddenEnv != NULL && strcmp(hiddenEnv, "1") == 0) {
        AXStepLog(@"AXBALLHIDDEN=1 -> skip setHidden:NO, window stays hidden");
    } else {
        invokeSetter("setHidden:", &shown, sizeof(shown));
    }

    self.remoteBubbleView = win;
    self.remoteWindowAddress = win;

    // step23 dlopen 探针（AXDLPROBE=1 触发，单变量，不碰已验证注入链）：
    // 验证 RemoteArbCall 能否在 SpringBoard 内 dlopen 系统 dylib 并读回 dlerror。
    // 系统库在 dyld 共享缓存，本地/远程地址一致，不涉及自签 library validation，
    // 是验证「RemoteCall → dlopen」通路本身是否可用的最小实验。
    const char *dlEnv = getenv("AXDLPROBE");
    if (dlEnv != NULL && strcmp(dlEnv, "1") == 0) {
        AXStepLog(@"DLPROBE begin pid=%d", proc.pid);
        const char *sysPath = "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices";
        uint64_t mem = proc.trojanMem;
        BOOL wrote = [proc remote_write:mem from:sysPath size:strlen(sysPath) + 1];
        AXStepLog(@"DLPROBE wrote=%d mem=%llu", wrote, mem);
        // dlopen 走本地函数指针（共享缓存地址一致），成功返回非 0 句柄。
        // 用 RTLD_LAZY(1) 最快返回，只验证通路，不做符号解析。
        uint64_t hSys = RemoteArbCallWithTimeout(15, proc, dlopen, mem, (uint64_t)RTLD_LAZY);
        AXStepLog(@"DLPROBE dlopen(BBS)=%llu", hSys);
        AXStepLog(@"DLPROBE end");
    }

    // step24: 在 step23 已证实 RemoteArbCall→dlopen 通路可用后，单变量验证自签 handler dylib。
    // 仅 AXHANDLER=1 触发，沿用已验证窗口和 NSInvocation 链，不改动红球主体逻辑。
    const char *handlerEnv = getenv("AXHANDLER");
    if (handlerEnv != NULL && strcmp(handlerEnv, "1") == 0) {
        const char *bundlePath = [[[NSBundle mainBundle] bundlePath] fileSystemRepresentation];
        // 诊断：本地工作区把产物名改成 libVantaHandler.dylib，但 CI 基线 workflow
        // 仍构建 libAXOverlayHandler.dylib。历史 dlopen=0 可能混入了"产物名不匹配"。
        // 这里同时探测两个候选，并在每次失败后读回 dlerror，一次拿到真实根因：
        //   a) image not found        -> 路径/产物名问题
        //   b) Library Validation     -> 自签 dylib 被 SpringBoard 平台签名校验拒绝
        NSArray<NSString *> *candidates = @[
            [NSString stringWithFormat:@"%s/Frameworks/libVantaHandler.dylib", bundlePath ?: ""],
            [NSString stringWithFormat:@"%s/Frameworks/libAXOverlayHandler.dylib", bundlePath ?: ""],
        ];
        for (NSString *dylibPath in candidates) {
            AXStepLog(@"HANDLER begin pid=%d win=%llu path=%@", proc.pid, win, dylibPath);
            BOOL localExists = [[NSFileManager defaultManager] fileExistsAtPath:dylibPath];
            AXStepLog(@"HANDLER localExists=%d", localExists);
            uint64_t p = remote_alloc_str(proc, dylibPath.fileSystemRepresentation);
            AXStepLog(@"HANDLER remotePath=%llu", p);
            uint64_t h = RemoteArbCallWithTimeout(15, proc, dlopen, p, (uint64_t)RTLD_NOW);
            AXStepLog(@"HANDLER dlopen=%llu", h);
            if (h == 0) {
                // dlerror 无形参；ARM64 下多传一个被忽略的 x0 实参是安全的，
                // 同时避免宏展开出零长度复合字面量触发编译警告。
                uint64_t errPtr = RemoteArbCallWithTimeout(10, proc, dlerror, (uint64_t)0);
                AXStepLog(@"HANDLER dlerror ptr=%llu", errPtr);
                if (errPtr != 0) {
                    char errBuf[512] = {0};
                    BOOL ok = [proc remoteRead:errPtr to:errBuf size:sizeof(errBuf) - 1];
                    errBuf[sizeof(errBuf) - 1] = '\0';
                    AXStepLog(@"HANDLER dlerror read=%d msg=%s", ok, errBuf);
                }
                continue;
            }
            uint64_t probeName = remote_alloc_str(proc, "VantaHandlerProbe");
            uint64_t attachName = remote_alloc_str(proc, "VantaHandlerAttach");
            uint64_t probe = RemoteArbCallWithTimeout(15, proc, dlsym, h, probeName);
            uint64_t attach = RemoteArbCallWithTimeout(15, proc, dlsym, h, attachName);
            AXStepLog(@"HANDLER dlsym probe=%llu attach=%llu", probe, attach);
            if (probe != 0) RemoteArbCallWithTimeout(15, proc, (void *)(uintptr_t)probe, (uint64_t)0x1234);
            if (attach != 0) RemoteArbCallWithTimeout(15, proc, (void *)(uintptr_t)attach, win);
            AXStepLog(@"HANDLER attach done");
            break;
        }
        AXStepLog(@"HANDLER end");
    }

    // step25: 不用注入代码，纯 RemoteCall 判定这个野生 window 是否进入触摸 hitTest 链。
    // 给 window 挂一个 UIPanGestureRecognizer（无需 target/action，UIGestureRecognizer 自身会跟踪 state）。
    // 之后每 0.5s 读回 recognizer 的 state：0=Possible 1=Began 2=Changed 3=Ended。
    // 若主机/手指在球上拖动时 state 变为 1/2/3 => hitTest 通；一直 0 => 不在事件链。
    const char *hitEnv = getenv("AXHITTEST");
    if (hitEnv != NULL && strcmp(hitEnv, "1") == 0) {
        AXStepLog(@"HITPROBE begin win=%llu", win);
        uint64_t clsPan = remote_getClass(proc, "UIPanGestureRecognizer");
        uint64_t selInit2 = remote_sel(proc, "init");
        uint64_t selAddGR = remote_sel(proc, "addGestureRecognizer:");
        uint64_t selState = remote_sel(proc, "state");
        uint64_t selLocInWin = remote_sel(proc, "locationInView:");
        AXStepLog(@"HITPROBE clsPan=%llu stateSel=%llu locSel=%llu", clsPan, selState, selLocInWin);
        uint64_t pan = RemoteArbCall(proc, objc_alloc, clsPan);
        AXStepLog(@"HITPROBE alloc pan=%llu", pan);
        if (pan != 0) {
            remote_msg(proc, pan, selPerform, selInit2, 0, 1, 0);
            remote_msg(proc, win, selPerform, selAddGR, pan, 1, 0);
            BOOL interactive = YES;
            invokeSetter("setUserInteractionEnabled:", &interactive, sizeof(interactive));
            AXStepLog(@"HITPROBE attached pan=%llu win=%llu", pan, win);
            self.axHitPan = pan;
            // 每 0.5s 采样一次 state，共 16 次（8s），覆盖 HID 注入窗口。
            // 用 main queue 采样，与注入链同线程，避免 RemoteCall trojan 线程竞态。
            for (int i = 0; i < 16; i++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * i * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    uint64_t st = remote_msg(proc, pan, selState, 0, 0, 0, 0);
                    AXStepLog(@"HITPROBE sample[%d] pan=%llu state=%llu", i, pan, st);
                });
            }
        }
        AXStepLog(@"HITPROBE end");
    }

    // step39: 窗口落地后，在 SpringBoard 内注册 scoped BKS HID callback，
    // 让退后台的 AX 仍能收到跨 App 触摸（App 进程 callback 退后台静默已实证）。
    NSError *cbError = nil;
    BOOL cbOK = [self installSpringBoardHIDCallbackWithError:&cbError];
    AXStepLog(@"SBCB install after overlay cbOK=%d err=%@", cbOK ? 1 : 0, cbError.localizedDescription);

    return YES;
}

// step14: stdout/stderr 不进 syslog，诊断落盘到 Documents/axstep.log，用 pymobiledevice3 拉取。
static void AXStepLog(NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    static NSFileHandle *fh = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [doc stringByAppendingPathComponent:@"axstep.log"];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    });
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    [fh seekToEndOfFile];
    [fh writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
    [fh synchronizeFile];
}

// step39 — SpringBoard scoped BKS HID callback。
// 真机三轮对照（ROOT_CAUSE_HITREJECT.md §九）证明：App 进程注册的 BKS callback 退后台即静默，
// 跨 App 触摸必须由常驻的 SpringBoard 进程接收。此处把一段纯 C callback 机器码写入
// SpringBoard 的 RWX 页，用 BKSHIDEventRegisterEventCallback 注册；callback 只把 digitizer
// finger 坐标写入共享 buffer，App 侧用 remoteRead 轮询，复用 AXHIDTouchManager 状态机。
// 与 AX Pro Max 同源路径：mach_vm 直写代码，绕开 dyld / Library Validation。
- (BOOL)installSpringBoardHIDCallbackWithError:(NSError **)error {
    const char *cbEnv = getenv("AXSBCB");
    if (cbEnv && strcmp(cbEnv, "0") == 0) {
        AXStepLog(@"SBCB disabled by AXSBCB=0");
        return NO;
    }
    if (self.springBoardHIDCallbackInstalled) {
        AXStepLog(@"SBCB already installed");
        return YES;
    }
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (!proc) {
        if (error) *error = CrossAppError(CrossAppErrorBackendNotReady, @"SBCB: RemoteCall 未绑定");
        return NO;
    }

    // ---- 1) 在 SpringBoard 内加载承载这些 C 符号的系统镜像 ----
    // 根因修复：此前用本地 dlsym(RTLD_DEFAULT,"dlsym"/"dlopen"/"mmap") 动态取址，
    // arm64e 上取回的是带 PAC 的函数指针，nativestrip 后跨进程跳转在入口 faulted，
    // 表现为 6 个符号全 0。改为与窗口链一致的编译期符号引用（shared cache 跨进程同址）。
    const char *bbsPath = "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices";
    uint64_t bbsPathMem = remote_alloc_str(proc, bbsPath);
    uint64_t hBBS = RemoteArbCallWithTimeout(15, proc, dlopen, bbsPathMem, (uint64_t)RTLD_LAZY);
    const char *iokitPath = "/System/Library/Frameworks/IOKit.framework/IOKit";
    uint64_t iokitPathMem = remote_alloc_str(proc, iokitPath);
    uint64_t hIOKit = RemoteArbCallWithTimeout(15, proc, dlopen, iokitPathMem, (uint64_t)RTLD_LAZY);
    AXStepLog(@"SBCB dlopen bbs=%llx iokit=%llx (local dlsym=%llx dlopen=%llx)",
              (unsigned long long)hBBS, (unsigned long long)hIOKit,
              (unsigned long long)(uintptr_t)dlsym(RTLD_DEFAULT, "dlsym"),
              (unsigned long long)(uintptr_t)dlsym(RTLD_DEFAULT, "dlopen"));

    // ---- 2) 本地解析符号（shared cache 跨进程同址）+ 去 PAC ----
    // 实测：远程 dlsym 调用在 SpringBoard 内 6 个符号全部返回 0（step39 动态取址、
    // step40 编译期引用都失败），而远程 dlopen 成功。改走 AX Pro Max 同源路径：
    // 本地 dlsym 拿地址 → nativestrip 去 PAC → 地址直接写进远程机器码 literal pool。
    void *localHandleBBS = dlopen(bbsPath, RTLD_LAZY);
    void *localHandleIOK = dlopen(iokitPath, RTLD_LAZY);
    #define LOCALSym(h, name) nativestrip((uint64_t)dlsym((h), (name)))
    uint64_t fGetType  = LOCALSym(localHandleIOK ?: RTLD_DEFAULT, "IOHIDEventGetType");
    uint64_t fGetChild = LOCALSym(localHandleIOK ?: RTLD_DEFAULT, "IOHIDEventGetChildren");
    uint64_t fArrCount = LOCALSym(RTLD_DEFAULT, "CFArrayGetCount");
    uint64_t fArrGet   = LOCALSym(RTLD_DEFAULT, "CFArrayGetValueAtIndex");
    uint64_t fGetFloat = LOCALSym(localHandleIOK ?: RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    uint64_t fRegister = LOCALSym(localHandleBBS ?: RTLD_DEFAULT, "BKSHIDEventRegisterEventCallback");
    #undef LOCALSym
    AXStepLog(@"SBCB symbols type=%llx child=%llx count=%llx get=%llx float=%llx reg=%llx",
              (unsigned long long)fGetType, (unsigned long long)fGetChild,
              (unsigned long long)fArrCount, (unsigned long long)fArrGet,
              (unsigned long long)fGetFloat, (unsigned long long)fRegister);
    if (!fGetType || !fGetChild || !fGetFloat || !fRegister) {
        if (error) *error = CrossAppError(CrossAppErrorHIDCallbackFailed, @"SBCB: 符号解析失败");
        return NO;
    }

    // ---- 3) 远程 RWX 页 + 共享 buffer（一页 16KB，前 0x100 放 buffer，后面放代码）----
    uint64_t rwx = RemoteArbCallWithTimeout(100, proc, mmap, 0, (uint64_t)16384,
                    (uint64_t)(VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE),
                    (uint64_t)(MAP_PRIVATE | MAP_ANON), (uint64_t)-1, (uint64_t)0);
    if (!rwx || rwx == UINT64_MAX) {
        // 退回 RW 页（无 execute）：callback 会被 PAC/页保护拦，记录后放弃。
        rwx = RemoteArbCallWithTimeout(100, proc, mmap, 0, (uint64_t)16384,
                    (uint64_t)(VM_PROT_READ | VM_PROT_WRITE),
                    (uint64_t)(MAP_PRIVATE | MAP_ANON), (uint64_t)-1, (uint64_t)0);
        AXStepLog(@"SBCB RWX denied, fallback RW page=%llx", (unsigned long long)rwx);
    } else {
        AXStepLog(@"SBCB RWX page=%llx", (unsigned long long)rwx);
    }
    if (!rwx || rwx == UINT64_MAX) {
        if (error) *error = CrossAppError(CrossAppErrorHIDCallbackFailed, @"SBCB: mmap 失败");
        return NO;
    }
    // step42 根因修复：RemoteCall 初始化 trojanMem 时是 mmap 后立刻 memset 触发页驻留，
    // 之后 remote_write 才能通过 vmmapremotepage 找到 vm object。新匿名页若不先写脏一次，
    // vmmapfindentry 查不到对应 vm object -> "写 buffer 失败"。这里补上远程 memset。
    RemoteArbCallWithTimeout(100, proc, memset, rwx, (uint64_t)0, (uint64_t)16384);
    AXStepLog(@"SBCB memset page done rwx=%llx", (unsigned long long)rwx);
    uint64_t bufferAddr = rwx;              // buffer 在页首
    uint64_t codeAddr = rwx + 0x1000;       // 代码在 +0x1000，隔离

    // ---- 3) patch 机器码字面量池 ----
    // step44 零 blr 诊断版：callback 不调用任何系统函数，只需要 SHMEM 槽。
    // 其余函数槽宏已置 0x0，若再 PATCH 会覆盖前几条指令，必须跳过。
    uint8_t code[kSBCBCodeLen];
    memcpy(code, kSBCBCode, kSBCBCodeLen);
    #define PATCH64(off, val) do { memcpy(code + (off), &(uint64_t){(val)}, 8); } while(0)
    PATCH64(SBCB_OFF_SHMEM,   bufferAddr);
    #undef PATCH64
    // 先清 buffer 并置 enable=1
    uint8_t zero[0x100] = {0};
    zero[0] = 1; // enable
    if (![proc remote_write:bufferAddr from:zero size:0x100]) {
        if (error) *error = CrossAppError(CrossAppErrorHIDCallbackFailed, @"SBCB: 写 buffer 失败");
        return NO;
    }
    if (![proc remote_write:codeAddr from:code size:kSBCBCodeLen]) {
        if (error) *error = CrossAppError(CrossAppErrorHIDCallbackFailed, @"SBCB: 写代码失败");
        return NO;
    }
    // 回读自证：patch 后的关键槽位必须是期望值
    uint64_t verify = [proc remoteRead64From:codeAddr + SBCB_OFF_SHMEM];
    if (verify != bufferAddr) {
        AXStepLog(@"SBCB VERIFY FAIL shmem=%llx expect=%llx", (unsigned long long)verify, (unsigned long long)bufferAddr);
        if (error) *error = CrossAppError(CrossAppErrorHIDCallbackFailed, @"SBCB: 代码回读不一致");
        return NO;
    }

    // ---- 4) 注册 callback（按 SpringBoard 的 PAC A-key 签名）----
    // step42 崩溃报告 SpringBoard-2026-11-29-193606.ips 铁证：
    //   EXC_BAD_ACCESS KERN_PROTECTION_FAILURE at callback 入口 0x706e5d000
    //   faulting frame = 注入的 callback，触发线程 UIEventFetcher threadMain。
    // 裸地址注册后，SpringBoard 通过 braa 调用 callback 时 PAC 校验失败。
    // AX_ENTRY_LANDING_PLAN.md:99：callback 指针必须 remotepac(SB thread, addr, 0)。
    uint64_t signedCB = codeAddr;
    uint64_t signThread = proc.trojanThreadAddr;   // SpringBoard 内的线程，含 SB 的 PAC key
    if (signThread) {
        signedCB = remotepac(signThread, codeAddr, 0);
        AXStepLog(@"SBCB PAC signed cb=%llx -> %llx (thread=%llx)",
                  (unsigned long long)codeAddr, (unsigned long long)signedCB,
                  (unsigned long long)signThread);
    } else {
        AXStepLog(@"SBCB PAC WARN no sign thread, use raw cb=%llx", (unsigned long long)codeAddr);
    }
    RemoteArbCallWithTimeout(15, proc, (void *)fRegister, signedCB);
    AXStepLog(@"SBCB REGISTER called cb=%llx reg=%llx", (unsigned long long)signedCB, (unsigned long long)fRegister);

    self.sbcbRemoteCode = codeAddr;
    self.sbcbRemoteBuffer = bufferAddr;
    self.springBoardHIDCallbackInstalled = YES;

    // ---- 5) App 侧轮询：remoteRead 读共享 buffer，驱动现有状态机 ----
    __weak typeof(self) weakSelf = self;
    dispatch_queue_t pollQ = dispatch_queue_create("com.vantahud.sbcb.poll", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, pollQ);
    dispatch_source_set_timer(timer, dispatch_walltime(NULL, 0), 8 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        typeof(self) self = weakSelf;
        if (!self || !self.springBoardHIDCallbackInstalled) return;
        RemoteCall *p = (RemoteCall *)self.laraRemoteCall;
        if (!p) return;
        uint8_t buf[0x60] = {0};
        if (![p remoteRead:self.sbcbRemoteBuffer to:buf size:0x60]) return;
        uint64_t *u = (uint64_t *)buf;
        uint64_t evCount = u[2];           // +0x10
        // step44 心跳：每 500ms（~62 ticks）无条件打印一次 evCount，
        // 与 callback 是否写过无关。ev=0 持续 => callback 未被调用；ev 增长 => 已调用。
        static uint64_t sPollTick = 0;
        if ((sPollTick++ % 62) == 0) {
            AXStepLog(@"SBCB POLLHB ev=%llu contact=%llu", (unsigned long long)evCount,
                      (unsigned long long)u[9]);
        }
        if (evCount == self.sbcbLastSeq) return;   // 无新事件
        self.sbcbLastSeq = evCount;
        uint32_t type = *(uint32_t *)(buf + 0x0c);
        double x, y; memcpy(&x, buf + 0x18, 8); memcpy(&y, buf + 0x20, 8);
        uint64_t contact = u[9];           // +0x48
        BOOL isDown = (contact && self.sbcbLastKind == 0);
        BOOL isUp   = (!contact && self.sbcbLastKind != 0);
        if (evCount % 30 == 1) {
            AXStepLog(@"SBCB POLL ev=%llu type=%u contact=%llu pt=(%.1f,%.1f) kind=%llu",
                      (unsigned long long)evCount, type, (unsigned long long)contact, x, y,
                      (unsigned long long)(isDown ? 1 : (isUp ? 3 : 2)));
        }
        self.sbcbLastKind = contact ? 1 : 0;
        // 把 SpringBoard 全局触点喂进状态机：DOWN/MOVE/UP 与命中/拖动/tap 判定复用已验证逻辑。
        [[AXHIDTouchManager sharedManager] ax_feedRemoteTouchX:(CGFloat)x y:(CGFloat)y down:isDown up:isUp];
    });
    dispatch_resume(timer);
    self.sbcbPollTimer = timer;

    AXStepLog(@"SBCB INSTALL OK code=%llx buffer=%llx", (unsigned long long)codeAddr, (unsigned long long)bufferAddr);
    return YES;
}

- (void)stopSpringBoardHIDCallback {
    if (self.sbcbPollTimer) {
        dispatch_source_cancel(self.sbcbPollTimer);
        self.sbcbPollTimer = nil;
    }
    if (self.sbcbRemoteBuffer && self.laraRemoteCall) {
        uint8_t disable = 0;
        [(RemoteCall *)self.laraRemoteCall remote_write:self.sbcbRemoteBuffer from:&disable size:1];
    }
    self.springBoardHIDCallbackInstalled = NO;
    AXStepLog(@"SBCB STOP");
}

- (BOOL)installCrossAppOverlayWithWindowLevel:(double)windowLevel error:(NSError **)error {
    // 首选：lara RemoteCall 直连 SpringBoard（真正落地的跨 App 通道）。
    if (self.laraRemoteCall == nil) {
        NSError *bindError = nil;
        if (![self bindLaraRemoteCallForSpringBoardWithError:&bindError]) {
            if (error) {
                *error = bindError;
            }
            return NO;
        }
    }
    return [self installLaraSpringBoardOverlayWithWindowLevel:windowLevel error:error];
}

// step19: 实时移动跨 App 球。复用 install 缓存的 NSInvocation selector，
// 在 SpringBoard 主线程对 win 执行 setFrame:，规避 trojan 线程 objc 返回优化崩溃。
- (BOOL)moveOverlayToPoint:(CGPoint)point error:(NSError **)error {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    uint64_t win = self.remoteWindowAddress;
    // step30: 主线程禁止 RemoteCall。历史崩溃 0x8BADF00D 就是主线程卡在 waitexc。
    if ([NSThread isMainThread]) {
        NSLog(@"[AXMOVE] REFUSE main-thread RemoteCall move (%.1f,%.1f)", point.x, point.y);
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"主线程禁止远程移动");
        return NO;
    }
    if (proc == nil || win == 0 || self.axClsNSInvocation == 0) {
        if (error) *error = CrossAppError(CrossAppErrorBackendNotReady,
                                          @"跨 App 球未安装或 invocation 未缓存");
        return NO;
    }
    // 记录圆心，frame 以 60x60 反推原点；吸边限制在屏幕内。
    CGFloat size = 60.0;
    CGSize screen = self.axScreenPtSize;
    if (screen.width < 100.0 || screen.height < 100.0) screen = CGSizeMake(393.0, 852.0);
    CGFloat originX = MAX(0, MIN(point.x - size/2.0, screen.width - size));
    CGFloat originY = MAX(0, MIN(point.y - size/2.0, screen.height - size));
    CGPoint requestedCenter = CGPointMake(originX + size/2.0, originY + size/2.0);
    CGRect frame = CGRectMake(originX, originY, size, size);

    uint64_t targetSel = self.axSelSetFrame;
    if (targetSel == 0) {
        targetSel = remote_sel(proc, "setFrame:");
        self.axSelSetFrame = targetSel;
    }
    if (targetSel == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 setFrame: selector=0");
        return NO;
    }
    uint64_t sig = remote_msg(proc, win, self.axSelSigFor, targetSel, 0, 0, 0);
    if (sig == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 methodSignatureForSelector:=0");
        return NO;
    }
    uint64_t inv = remote_msg(proc, self.axClsNSInvocation, self.axSelInvWithSig, sig, 0, 0, 0);
    if (inv == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 invocationWithMethodSignature:=0");
        return NO;
    }
    if (remote_msg(proc, inv, self.axSelSetSelector, targetSel, 0, 0, 0) != 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 setSelector: 返回非0");
        return NO;
    }
    BOOL wrote = [proc remote_write:proc.trojanMem from:&frame size:sizeof(frame)];
    if (!wrote) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程写入 frame 失败");
        return NO;
    }
    if (remote_msg(proc, inv, self.axSelSetArg, proc.trojanMem, 2, 0, 0) != 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 setArgument: 返回非0");
        return NO;
    }
    if (remote_msg(proc, inv, self.axSelPerform, self.axSelInvokeTarget, win, 1, 0) != 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程 invokeWithTarget: 返回非0");
        return NO;
    }
    // P0-05/P1-04: 远程操作全部成功后才更新已确认坐标；失败时保留上一次真实位置。
    @synchronized (self) {
        self.bubbleCenter = requestedCenter;
    }
    // P0-05: 写入线程安全 center 快照供 HID 队列命中判断（只读，不调用 UIKit）。
    [[AXHIDTouchManager sharedManager] ax_updateCenterSnapshot:requestedCenter];
    return YES;
}

- (void)requestOverlayMoveToPoint:(CGPoint)point {
    if (self.remoteMoveSuspended) {
        return;
    }
    @synchronized (self) {
        self.axPendingMoveCenter = point;
        if (self.axMoveScheduled) {
            return;   // 已有排队的 drain，最新点会覆盖上一个，天然合并中间帧
        }
        self.axMoveScheduled = YES;
    }
    dispatch_async(self.axRemoteQueue, ^{
        [self ax_drainPendingMoves];
    });
}

// 串行消费待移动点：一次只发一个远程 setFrame，低延迟时继续追最新点。
// 单次超时即熔断，绝不让 RemoteCall 积压把 SpringBoard 一起拖死。
- (void)ax_drainPendingMoves {
    for (;;) {
        CGPoint target;
        @synchronized (self) {
            if (!self.axMoveScheduled) return;
            target = self.axPendingMoveCenter;
        }
        if (self.remoteMoveSuspended) {
            @synchronized (self) { self.axMoveScheduled = NO; }
            return;
        }
        NSTimeInterval t0 = CFAbsoluteTimeGetCurrent();
        NSError *moveError = nil;
        BOOL ok = [self moveOverlayToPoint:target error:&moveError];
        NSTimeInterval cost = CFAbsoluteTimeGetCurrent() - t0;
        self.axMoveAppliedCount += 1;
        if (!ok) {
            self.remoteMoveSuspended = YES;
            NSLog(@"[AXMOVE] suspended after failure ok=0 cost=%.3f err=%@",
                  cost, moveError.localizedDescription ?: @"-");
            @synchronized (self) { self.axMoveScheduled = NO; }
            return;
        }
        if (cost > 0.8) {
            self.remoteMoveSuspended = YES;
            NSLog(@"[AXMOVE] suspended slow call cost=%.3f (threshold 0.8s)", cost);
            @synchronized (self) { self.axMoveScheduled = NO; }
            return;
        }
        if ((self.axMoveAppliedCount % 10) == 1) {
            NSLog(@"[AXMOVE] applied #%lu (%.1f,%.1f) cost=%.3f",
                  (unsigned long)self.axMoveAppliedCount, target.x, target.y, cost);
        }
        @synchronized (self) {
            if (CGPointEqualToPoint(self.axPendingMoveCenter, target)) {
                self.axMoveScheduled = NO;
                return;
            }
        }
    }
}

- (void)requestControlPanelToggle {
    dispatch_async(self.axRemoteQueue, ^{
        NSError *panelError = nil;
        BOOL ok = [self toggleRemoteControlPanelWithError:&panelError];
        NSLog(@"[AXPANEL] toggle from tap ok=%d visible=%d err=%@",
              ok ? 1 : 0, [self isRemoteControlPanelVisible] ? 1 : 0,
              panelError.localizedDescription ?: @"-");
    });
}

- (CGPoint)currentOverlayCenter {
    @synchronized (self) {
        return self.bubbleCenter;
    }
}

// ============================================================================
// step28: CONTROL 面板 —— 纯 RemoteCall + NSInvocation 在 SpringBoard 内建树。
// 原则：返回对象/结构体的 selector 全部走 NSInvocation + 主线程 invokeWithTarget:；
// trojan 线程只跑 C 函数与纯内存拷贝；禁止裸 remote_msg 返回对象（fake LR 崩溃）。
// 独立面板 UIWindow，避免被红球 win.layer 的 masksToBounds 裁切。
// 交互由本进程 HID 全局坐标判定，面板窗口 userInteractionEnabled=NO。
// ============================================================================

- (uint64_t)ax_panelInvokeSetterOn:(uint64_t)target selector:(const char *)selName argPtr:(void *)argPtr argSize:(size_t)argSize {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || self.axClsNSInvocation == 0 || target == 0) return 0;
    uint64_t targetSel = remote_sel(proc, selName);
    if (targetSel == 0) return 0;
    uint64_t sig = remote_msg(proc, target, self.axSelSigFor, targetSel, 0, 0, 0);
    if (sig == 0) return 0;
    uint64_t inv = remote_msg(proc, self.axClsNSInvocation, self.axSelInvWithSig, sig, 0, 0, 0);
    if (inv == 0) return 0;
    remote_msg(proc, inv, self.axSelSetSelector, targetSel, 0, 0, 0);
    if (argPtr != NULL && argSize > 0) {
        if (![proc remote_write:proc.trojanMem from:argPtr size:argSize]) return 0;
        remote_msg(proc, inv, self.axSelSetArg, proc.trojanMem, 2, 0, 0);
    }
    remote_msg(proc, inv, self.axSelPerform, self.axSelInvokeTarget, target, 1, 0);
    return inv;
}

- (uint64_t)ax_panelInvokeObjectGetter:(const char *)selName onTarget:(uint64_t)target {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || self.axClsNSInvocation == 0 || target == 0) return 0;
    uint64_t targetSel = remote_sel(proc, selName);
    if (targetSel == 0) return 0;
    uint64_t sig = remote_msg(proc, target, self.axSelSigFor, targetSel, 0, 0, 0);
    if (sig == 0) return 0;
    uint64_t inv = remote_msg(proc, self.axClsNSInvocation, self.axSelInvWithSig, sig, 0, 0, 0);
    if (inv == 0) return 0;
    remote_msg(proc, inv, self.axSelSetSelector, targetSel, 0, 0, 0);
    remote_msg(proc, inv, self.axSelPerform, self.axSelInvokeTarget, target, 1, 0);
    remote_msg(proc, inv, self.axSelGetReturn, proc.trojanMem, 0, 0, 0);
    return [proc remoteRead64From:proc.trojanMem];
}

- (uint64_t)ax_panelInvokeObjectGetter:(const char *)selName onTarget:(uint64_t)target argPtr:(void *)argPtr argSize:(size_t)argSize {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || self.axClsNSInvocation == 0 || target == 0) return 0;
    uint64_t targetSel = remote_sel(proc, selName);
    if (targetSel == 0) return 0;
    uint64_t sig = remote_msg(proc, target, self.axSelSigFor, targetSel, 0, 0, 0);
    if (sig == 0) return 0;
    uint64_t inv = remote_msg(proc, self.axClsNSInvocation, self.axSelInvWithSig, sig, 0, 0, 0);
    if (inv == 0) return 0;
    remote_msg(proc, inv, self.axSelSetSelector, targetSel, 0, 0, 0);
    if (argPtr != NULL && argSize > 0) {
        if (![proc remote_write:proc.trojanMem from:argPtr size:argSize]) return 0;
        remote_msg(proc, inv, self.axSelSetArg, proc.trojanMem, 2, 0, 0);
    }
    remote_msg(proc, inv, self.axSelPerform, self.axSelInvokeTarget, target, 1, 0);
    remote_msg(proc, inv, self.axSelGetReturn, proc.trojanMem, 0, 0, 0);
    return [proc remoteRead64From:proc.trojanMem];
}

- (uint64_t)ax_panelNSStringFromUTF8:(const char *)cstr {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || cstr == NULL || self.axClsNSString == 0) return 0;
    // 用独立 malloc 缓冲区，避免 remote_alloc_str 在 stack fallback 模式下
    // 返回 trojanMem 内地址，被随后 setArgument: 写入同一区域时自我覆盖。
    size_t len = strlen(cstr) + 1;
    uint64_t remoteCString = RemoteArbCall(proc, malloc, (uint64_t)len);
    if (remoteCString == 0) return 0;
    if (![proc remote_write:remoteCString from:cstr size:len]) return 0;
    uint64_t result = [self ax_panelInvokeObjectGetter:"stringWithUTF8String:" onTarget:self.axClsNSString argPtr:&remoteCString argSize:sizeof(remoteCString)];
    RemoteArbCall(proc, free, remoteCString);
    AXPanelLog(@"NSString arg=0x%llx remoteC=0x%llx result=0x%llx", (unsigned long long)(uintptr_t)cstr, (unsigned long long)remoteCString, (unsigned long long)result);
    return result;
}

// step29: 给红球叠加视觉细节（描边环 + 高光 + 中心符号）。
// 完全复用面板链路已验证的远程 CALayer/CATextLayer/UIColor→CGColor 原语。
// 任何一步失败都只跳过该子层；底层红底圆是兜底，显示链路不受影响。
// AXPLAINBALL=1 时整体跳过，回退原来的纯色圆，便于 A/B 对照。
- (void)ax_decorateBubbleOnLayer:(uint64_t)winLayer window:(uint64_t)win {
    const char *plain = getenv("AXPLAINBALL");
    if (plain != NULL && strcmp(plain, "1") == 0) {
        AXPanelLog(@"BALLDECOR skipped (AXPLAINBALL=1)");
        return;
    }
    // step30: 分段门控。视觉装饰已改为 CGColor-free（见下），仍保留门控便于回归。
    //   AXDECOR_STEP=root   → 仅根层(frame/corner/masks)，挂到 winLayer
    //   AXDECOR_STEP=border → root + 描边(CALayer 默认黑色 borderColor)
    //   AXDECOR_STEP=text   → root + AX 文字(CATextLayer 默认黑色 foregroundColor)
    //   AXDECOR_STEP=all    → 全部（默认）
    const char *stepEnv = getenv("AXDECOR_STEP");
    // 默认关闭 CATextLayer 文字分支：远程 setString:/setAlignmentMode: 用远程 NSString，
    // 真机证实会触发 CoverSheet 锁屏（46161298016 回归）。黑环描边已满足"非纯色块"诉求。
    // 仅当显式 AXDECOR_STEP=text|all 时才开启，供后续单独研究，不进默认路径。
    BOOL wantBorder = YES, wantText = NO;
    if (stepEnv != NULL) {
        wantBorder = wantText = NO;
        if (strcmp(stepEnv, "border") == 0)      wantBorder = YES;
        else if (strcmp(stepEnv, "text") == 0)   wantText = YES;
        else if (strcmp(stepEnv, "all") == 0)    { wantBorder = wantText = YES; }
        // "root" 或其它值 → 全关，只保留根层
    }
    AXPanelLog(@"BALLDECOR stepEnv=%s border=%d text=%d",
               stepEnv ?: "(null)", wantBorder, wantText);
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || winLayer == 0) {
        AXPanelLog(@"BALLDECOR skipped (proc=nil or layer=0)");
        return;
    }

    // 需要 CALayer / CATextLayer 类，用面板已经缓存的；未缓存则现取一次。
    // 注意：不再取 UIColor 类，也不再调用任何 CGColor getter —— 这一步是锁屏元凶。
    uint64_t clsLayer = self.axClsCALayer != 0 ? self.axClsCALayer : remote_getClass(proc, "CALayer");
    uint64_t clsText  = self.axClsCATextLayer != 0 ? self.axClsCATextLayer : remote_getClass(proc, "CATextLayer");
    uint64_t selInit  = self.axSelAllocInit != 0 ? self.axSelAllocInit : remote_sel(proc, "init");
    if (clsLayer == 0 || selInit == 0) {
        AXPanelLog(@"BALLDECOR skip: clsLayer=%llu selInit=%llu",
                   (unsigned long long)clsLayer, (unsigned long long)selInit);
        return;
    }

    // CGColor-free 视觉：
    //   - 描边：只设 borderWidth，用 CALayer 默认 borderColor（系统黑色），
    //     完全不读 CGColor。黑环叠在红球上立刻形成层次。
    //   - 符号：CATextLayer 只设 string/fontSize/alignment，
    //     默认 foregroundColor 为黑色，AX 字样在红底上可见。
    //   - 高光：原半透明白高光依赖 CGColor，已移除；改用根层 zPosition/opacity 提供质感。
    // 装饰根层：内缩 1pt，避免 borderWidth 被 winLayer.masksToBounds 裁掉。
    uint64_t decor = RemoteArbCall(proc, objc_alloc, clsLayer);
    if (decor == 0) { AXPanelLog(@"BALLDECOR decor alloc=0"); return; }
    remote_msg(proc, decor, self.axSelPerform, selInit, 0, 1, 0);
    CGRect full = CGRectMake(1, 1, 58, 58);
    [self ax_panelInvokeSetterOn:decor selector:"setFrame:" argPtr:&full argSize:sizeof(full)];
    CGFloat dr = 29.0;
    [self ax_panelInvokeSetterOn:decor selector:"setCornerRadius:" argPtr:&dr argSize:sizeof(dr)];
    BOOL dm = YES;
    [self ax_panelInvokeSetterOn:decor selector:"setMasksToBounds:" argPtr:&dm argSize:sizeof(dm)];
    CGFloat zRoot = 10.0;
    [self ax_panelInvokeSetterOn:decor selector:"setZPosition:" argPtr:&zRoot argSize:sizeof(zRoot)];
    if (wantBorder) {
        CGFloat borderW = 4.0;
        uint64_t rBorder = [self ax_panelInvokeSetterOn:decor selector:"setBorderWidth:" argPtr:&borderW argSize:sizeof(borderW)];
        // 刻意不调用 setBorderColor: —— CALayer 默认黑色即描边色，避免远程 CGColor。
        AXPanelLog(@"BALLDECOR borderW inv=0x%llx", (unsigned long long)rBorder);
    }

    // 中心符号：AX 字样，用 CATextLayer 默认黑色前景色，不碰 CGColor。
    if (clsText != 0 && wantText) {
        // ax_panelNSStringFromUTF8: 依赖 self.axClsNSString，该缓存只在面板安装阶段
        // 才赋值；装饰早于面板安装调用，此时仍为 0，会让 AX 字样静默跳过（str=0）。
        // 现场取一次 NSString 类兜底。
        if (self.axClsNSString == 0) {
            self.axClsNSString = remote_getClass(proc, "NSString");
        }
        uint64_t nsStr = [self ax_panelNSStringFromUTF8:"AX"];
        uint64_t txt = RemoteArbCall(proc, objc_alloc, clsText);
        AXPanelLog(@"BALLDECOR text cls=0x%llx str=0x%llx txt=0x%llx",
                   (unsigned long long)clsText, (unsigned long long)nsStr, (unsigned long long)txt);
        if (nsStr != 0 && txt != 0) {
            remote_msg(proc, txt, self.axSelPerform, selInit, 0, 1, 0);
            CGRect tr = CGRectMake(0, 16, 58, 28);
            uint64_t rFrame = [self ax_panelInvokeSetterOn:txt selector:"setFrame:" argPtr:&tr argSize:sizeof(tr)];
            uint64_t rStr   = [self ax_panelInvokeSetterOn:txt selector:"setString:" argPtr:&nsStr argSize:sizeof(nsStr)];
            uint64_t alignCenter = [self ax_panelNSStringFromUTF8:"center"];
            uint64_t rAlign = 0;
            if (alignCenter) rAlign = [self ax_panelInvokeSetterOn:txt selector:"setAlignmentMode:" argPtr:&alignCenter argSize:sizeof(alignCenter)];
            CGFloat fs = 20.0;
            uint64_t rFont = [self ax_panelInvokeSetterOn:txt selector:"setFontSize:" argPtr:&fs argSize:sizeof(fs)];
            CGFloat zText = 12.0;
            [self ax_panelInvokeSetterOn:txt selector:"setZPosition:" argPtr:&zText argSize:sizeof(zText)];
            // 刻意不调用 setForegroundColor: —— CATextLayer 默认黑色即前景色。
            uint64_t rAdd = [self ax_panelInvokeSetterOn:decor selector:"addSublayer:" argPtr:&txt argSize:sizeof(txt)];
            AXPanelLog(@"BALLDECOR text align=0x%llx frame=0x%llx str=0x%llx alignSet=0x%llx font=0x%llx add=0x%llx",
                       (unsigned long long)alignCenter, (unsigned long long)rFrame, (unsigned long long)rStr,
                       (unsigned long long)rAlign, (unsigned long long)rFont, (unsigned long long)rAdd);
        }
    }

    uint64_t rRoot = [self ax_panelInvokeSetterOn:winLayer selector:"addSublayer:" argPtr:&decor argSize:sizeof(decor)];
    self.axBallDecorRoot = decor;
    self.axBallDecorated = YES;
    AXPanelLog(@"BALLDECOR done(cgfree) step=%s decor=0x%llx rootAdd=0x%llx",
               stepEnv ?: "all", (unsigned long long)decor, (unsigned long long)rRoot);
}

- (BOOL)installRemoteControlPanelWithError:(NSError **)error {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    if (proc == nil || self.axClsNSInvocation == 0 || self.remoteWindowAddress == 0) {
        if (error) *error = CrossAppError(CrossAppErrorBackendNotReady, @"跨 App 球未安装或 invocation 未缓存，无法构建面板");
        return NO;
    }
    AXPanelLog(@"INSTALL begin pid=%d ballWin=0x%llx", proc.pid, (unsigned long long)self.remoteWindowAddress);

    self.axClsNSString    = remote_getClass(proc, "NSString");
    self.axClsCALayer     = remote_getClass(proc, "CALayer");
    self.axClsCATextLayer = remote_getClass(proc, "CATextLayer");
    self.axClsUIColor     = remote_getClass(proc, "UIColor");
    uint64_t clsUIWindow  = remote_getClass(proc, "UIWindow");
    self.axSelAllocInit   = remote_sel(proc, "init");
    uint64_t selPerform   = self.axSelPerform;
    AXPanelLog(@"classes NSString=%llu CALayer=%llu CATextLayer=%llu UIColor=%llu UIWindow=%llu", (unsigned long long)self.axClsNSString, (unsigned long long)self.axClsCALayer, (unsigned long long)self.axClsCATextLayer, (unsigned long long)self.axClsUIColor, (unsigned long long)clsUIWindow);
    if (self.axClsCALayer == 0 || self.axClsCATextLayer == 0 || self.axClsNSString == 0 || clsUIWindow == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"SpringBoard 内解析 CALayer/CATextLayer/NSString/UIWindow 失败");
        return NO;
    }

    uint64_t panelWin = RemoteArbCall(proc, objc_alloc, clsUIWindow);
    if (panelWin == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"objc_alloc(UIWindow)=0");
        return NO;
    }
    remote_msg(proc, panelWin, selPerform, self.axSelAllocInit, 0, 1, 0);
    CGRect panelFrame = CGRectMake(20, 60, 320, 260);
    [self ax_panelInvokeSetterOn:panelWin selector:"setFrame:" argPtr:&panelFrame argSize:sizeof(panelFrame)];
    double panelLevel = 9999999.0;
    [self ax_panelInvokeSetterOn:panelWin selector:"setWindowLevel:" argPtr:&panelLevel argSize:sizeof(panelLevel)];
    BOOL interact = NO;
    [self ax_panelInvokeSetterOn:panelWin selector:"setUserInteractionEnabled:" argPtr:&interact argSize:sizeof(interact)];
    uint64_t panelWinLayer = [self ax_panelInvokeObjectGetter:"layer" onTarget:panelWin];
    AXPanelLog(@"panelWin=0x%llx layer=0x%llx", (unsigned long long)panelWin, (unsigned long long)panelWinLayer);
    if (panelWinLayer == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"取 panelWin.layer 失败");
        return NO;
    }

    uint64_t panel = RemoteArbCall(proc, objc_alloc, self.axClsCALayer);
    if (panel == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"objc_alloc(CALayer)=0");
        return NO;
    }
    remote_msg(proc, panel, selPerform, self.axSelAllocInit, 0, 1, 0);
    CGRect rootFrame = CGRectMake(0, 0, 320, 260);
    [self ax_panelInvokeSetterOn:panel selector:"setFrame:" argPtr:&rootFrame argSize:sizeof(rootFrame)];
    CGFloat radius = 16.0;
    [self ax_panelInvokeSetterOn:panel selector:"setCornerRadius:" argPtr:&radius argSize:sizeof(radius)];
    BOOL masks = YES;
    [self ax_panelInvokeSetterOn:panel selector:"setMasksToBounds:" argPtr:&masks argSize:sizeof(masks)];
    uint64_t black = [self ax_panelInvokeObjectGetter:"blackColor" onTarget:self.axClsUIColor];
    CGFloat alpha = 0.72;
    uint64_t translucent = black ? [self ax_panelInvokeObjectGetter:"colorWithAlphaComponent:" onTarget:black argPtr:&alpha argSize:sizeof(alpha)] : 0;
    uint64_t blackCG = translucent ? [self ax_panelInvokeObjectGetter:"CGColor" onTarget:translucent] : 0;
    if (blackCG) [self ax_panelInvokeSetterOn:panel selector:"setBackgroundColor:" argPtr:&blackCG argSize:sizeof(blackCG)];
    AXPanelLog(@"panel root=0x%llx bgCG=0x%llx", (unsigned long long)panel, (unsigned long long)blackCG);

    uint64_t white = [self ax_panelInvokeObjectGetter:"whiteColor" onTarget:self.axClsUIColor];
    uint64_t whiteCG = white ? [self ax_panelInvokeObjectGetter:"CGColor" onTarget:white] : 0;
    const char *rows[3] = {
        "AX Pro Max CONTROL",
        "绘制功能 | 进阶功能 | 设置功能",
        "版本说明 | 主题设置     [退出 HUD]"
    };
    for (int i = 0; i < 3; i++) {
        uint64_t nsStr = [self ax_panelNSStringFromUTF8:rows[i]];
        if (nsStr == 0) { AXPanelLog(@"row %d string=0 SKIP", i); continue; }
        uint64_t txt = RemoteArbCall(proc, objc_alloc, self.axClsCATextLayer);
        if (txt == 0) { AXPanelLog(@"row %d alloc=0 SKIP", i); continue; }
        remote_msg(proc, txt, selPerform, self.axSelAllocInit, 0, 1, 0);
        CGRect rowRect = CGRectMake(16, 20 + i * 76, 288, 60);
        [self ax_panelInvokeSetterOn:txt selector:"setFrame:" argPtr:&rowRect argSize:sizeof(rowRect)];
        [self ax_panelInvokeSetterOn:txt selector:"setString:" argPtr:&nsStr argSize:sizeof(nsStr)];
        CGFloat fontSize = (i == 0) ? 20.0 : 15.0;
        [self ax_panelInvokeSetterOn:txt selector:"setFontSize:" argPtr:&fontSize argSize:sizeof(fontSize)];
        if (whiteCG) [self ax_panelInvokeSetterOn:txt selector:"setForegroundColor:" argPtr:&whiteCG argSize:sizeof(whiteCG)];
        [self ax_panelInvokeSetterOn:panel selector:"addSublayer:" argPtr:&txt argSize:sizeof(txt)];
        AXPanelLog(@"row %d txt=0x%llx added", i, (unsigned long long)txt);
    }

    [self ax_panelInvokeSetterOn:panelWinLayer selector:"addSublayer:" argPtr:&panel argSize:sizeof(panel)];
    BOOL hidden = YES;
    [self ax_panelInvokeSetterOn:panelWin selector:"setHidden:" argPtr:&hidden argSize:sizeof(hidden)];
    self.axPanelWindow = panelWin;
    self.axPanelRootLayer = panel;
    self.axPanelInstalled = YES;
    self.axPanelVisible = NO;
    AXPanelLog(@"INSTALL done panelWin=0x%llx root=0x%llx hidden=YES", (unsigned long long)panelWin, (unsigned long long)panel);
    return YES;
}

- (BOOL)setRemoteControlPanelHidden:(BOOL)hidden error:(NSError **)error {
    if (!self.axPanelInstalled || self.axPanelWindow == 0) {
        NSError *installErr = nil;
        if (![self installRemoteControlPanelWithError:&installErr]) {
            if (error) *error = installErr;
            return NO;
        }
    }
    uint64_t r = [self ax_panelInvokeSetterOn:self.axPanelWindow selector:"setHidden:" argPtr:&hidden argSize:sizeof(hidden)];
    if (r == 0) {
        if (error) *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"面板窗口 setHidden: 调用失败");
        return NO;
    }
    self.axPanelVisible = !hidden;
    AXPanelLog(@"SET HIDDEN=%d done panelWin=0x%llx", hidden ? 1 : 0, (unsigned long long)self.axPanelWindow);
    return YES;
}

- (BOOL)toggleRemoteControlPanelWithError:(NSError **)error {
    BOOL show = !self.axPanelVisible;
    return [self setRemoteControlPanelHidden:!show error:error];
}

- (BOOL)isRemoteControlPanelVisible {
    return self.axPanelVisible;
}

- (void)teardownRemoteCall {
    RemoteCall *rc = self.laraRemoteCall;
    AXTeardownLog(@"teardownRemoteCall ENTER rc=%d", (int)(rc != nil));
    if (rc == nil) {
        AXTeardownLog(@"teardownRemoteCall SKIP (rc=nil)");
        return;
    }
    int rcPid = (int)rc.pid;
    pid_t sbBefore = AXTeardownCurrentSpringBoardPID();
    AXStepLog(@"TEARDOWN begin pid=%d", rcPid);
    AXTeardownLog(@"teardownRemoteCall BEFORE destroyRemoteCall rcPid=%d sbPID(before)=%d", rcPid, sbBefore);
    int destroyRet = [rc destroyRemoteCall];
    AXTeardownLog(@"teardownRemoteCall AFTER destroyRemoteCall ret=%d rcPid=%d", destroyRet, rcPid);
    self.laraRemoteCall = nil;
    self.vtableBound = NO;
    memset(&_vtable, 0, sizeof(_vtable));
    pid_t sbAfter = AXTeardownCurrentSpringBoardPID();
    AXTeardownLog(@"teardownRemoteCall AFTER clear sbPID(after)=%d (before=%d) chan=%d", sbAfter, sbBefore, sbAfter == sbBefore);
    AXStepLog(@"TEARDOWN done");
}

- (void)removeCrossAppOverlayAndTeardown {
    RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
    uint64_t win = self.remoteWindowAddress;
    pid_t sbEnter = AXTeardownCurrentSpringBoardPID();
    AXTeardownLog(@"removeCrossAppOverlayAndTeardown ENTER pid=%d win=0x%llx sbPID=%d", proc ? (int)proc.pid : -1, (unsigned long long)win, sbEnter);
    AXStepLog(@"REMOVE+TEARDOWN begin pid=%d win=%llu", proc ? proc.pid : -1, win);

    if (proc != nil && win != 0 && self.axClsNSInvocation != 0) {
        // 在 SpringBoard 主线程对窗口执行 setHidden:YES，复用 install 时验证过的
        // NSInvocation invokeWithTarget: 路径，规避 trojan 线程 objc 返回优化崩溃。
        uint64_t targetSel = remote_sel(proc, "setHidden:");
        AXTeardownLog(@"setHidden: targetSel=0x%llu", (unsigned long long)targetSel);
        if (targetSel != 0) {
            uint64_t sig = remote_msg(proc, win, self.axSelSigFor, targetSel, 0, 0, 0);
            AXTeardownLog(@"setHidden: methodSignature ret=0x%llu", (unsigned long long)sig);
            if (sig != 0) {
                uint64_t inv = remote_msg(proc, self.axClsNSInvocation, self.axSelInvWithSig, sig, 0, 0, 0);
                AXTeardownLog(@"setHidden: invocationWithSignature ret=0x%llu", (unsigned long long)inv);
                if (inv != 0) {
                    uint64_t rSetSel = remote_msg(proc, inv, self.axSelSetSelector, targetSel, 0, 0, 0);
                    AXTeardownLog(@"setHidden: setSelector ret=%llu", (unsigned long long)rSetSel);
                    BOOL hidden = YES;
                    BOOL wroteHidden = [proc remote_write:proc.trojanMem from:&hidden size:sizeof(hidden)];
                    AXTeardownLog(@"setHidden: remote_write(hidden=YES)=%d", wroteHidden ? 1 : 0);
                    uint64_t rSetArg = remote_msg(proc, inv, self.axSelSetArg, proc.trojanMem, 2, 0, 0);
                    AXTeardownLog(@"setHidden: setArgument ret=%llu", (unsigned long long)rSetArg);
                    AXTeardownLog(@"setHidden: BEFORE invokeWithTarget win=0x%llx", (unsigned long long)win);
                    uint64_t rInvoke = remote_msg(proc, inv, self.axSelPerform, self.axSelInvokeTarget, win, 1, 0);
                    AXTeardownLog(@"setHidden: AFTER invokeWithTarget ret=%llu", (unsigned long long)rInvoke);
                    AXStepLog(@"REMOVE setHidden:YES invoked on win=%llu", win);
                } else {
                    AXTeardownLog(@"setHidden: SKIP invoke (invocation=0)");
                }
            } else {
                AXTeardownLog(@"setHidden: SKIP invoke (methodSignature=0)");
            }
        } else {
            AXTeardownLog(@"setHidden: SKIP invoke (targetSel=0)");
        }
    } else {
        AXTeardownLog(@"setHidden: SKIP (proc=%d win=0x%llx invocation=0x%llx)", (int)(proc != nil), (unsigned long long)win, (unsigned long long)self.axClsNSInvocation);
    }
    pid_t sbAfterHidden = AXTeardownCurrentSpringBoardPID();
    AXTeardownLog(@"after setHidden stage sbPID=%d (enter=%d) chan=%d", sbAfterHidden, sbEnter, sbAfterHidden == sbEnter);

    // step28: 球窗口隐藏后同步隐藏 CONTROL 面板窗口，避免遗留孤儿面板。
    if (proc != nil && self.axPanelWindow != 0) {
        BOOL panelHidden = YES;
        uint64_t panelRet = [self ax_panelInvokeSetterOn:self.axPanelWindow
                                               selector:"setHidden:"
                                                 argPtr:&panelHidden
                                                argSize:sizeof(panelHidden)];
        AXTeardownLog(@"panel setHidden:YES ret=0x%llx panelWin=0x%llx",
                      (unsigned long long)panelRet, (unsigned long long)self.axPanelWindow);
    } else {
        AXTeardownLog(@"panel setHidden:SKIP (panelWin=0x%llx)", (unsigned long long)self.axPanelWindow);
    }
    self.axPanelWindow = 0;
    self.axPanelRootLayer = 0;
    self.axPanelInstalled = NO;
    self.axPanelVisible = NO;

    AXTeardownLog(@"clear state: BEFORE remoteBubbleView=0x%llx remoteWindowAddress=0x%llx",
                  (unsigned long long)self.remoteBubbleView, (unsigned long long)self.remoteWindowAddress);
    self.remoteBubbleView = 0;
    self.remoteWindowAddress = 0;
    self.axBallDecorRoot = 0;
    self.axBallDecorated = NO;
    AXTeardownLog(@"clear state: AFTER remoteBubbleView=0x%llx remoteWindowAddress=0x%llx",
                  (unsigned long long)self.remoteBubbleView, (unsigned long long)self.remoteWindowAddress);
    AXTeardownLog(@"HID stop: BEFORE");
    [[AXHIDTouchManager sharedManager] stop];
    AXTeardownLog(@"HID stop: AFTER");
    AXTeardownLog(@"SBCB stop: BEFORE");
    [self stopSpringBoardHIDCallback];
    AXTeardownLog(@"SBCB stop: AFTER");
    AXTeardownLog(@"call teardownRemoteCall: BEFORE");
    [self teardownRemoteCall];
    AXTeardownLog(@"call teardownRemoteCall: AFTER");
    AXStepLog(@"REMOVE+TEARDOWN done");
    AXTeardownLog(@"removeCrossAppOverlayAndTeardown EXIT");
}

- (BOOL)installCrossAppOverlayViaSyscallChainWithWindowLevel:(double)windowLevel error:(NSError **)error {
    if (![self probeLocalSuspendedThreadSequenceWithError:error]) {
        return NO;
    }
    if (!self.vtableBound) {
        if (error) {
            *error = CrossAppError(CrossAppErrorUnavailable,
                                   @"AX syscall 序列已就绪，但 remote vtable 未绑定；跨 App 窗口尚未落地");
        }
        return NO;
    }

    // 解析 SpringBoard 内 Foundation/UIKit 关键符号。
    uint64_t pPthreadCreateSuspended = [self remoteFindSymbol:"/usr/lib/libsystem_c.dylib"
                                                       symbol:"pthread_create_suspended_np" error:error];
    if (pPthreadCreateSuspended == 0) return NO;
    uint64_t pPthreadMachThread = [self remoteFindSymbol:"/usr/lib/libsystem_c.dylib"
                                                  symbol:"pthread_mach_thread_np" error:error];
    if (pPthreadMachThread == 0) return NO;
    uint64_t pThreadGetState = [self remoteFindSymbol:"/usr/lib/libsystem_c.dylib"
                                               symbol:"thread_get_state" error:error];
    if (pThreadGetState == 0) return NO;
    uint64_t pThreadSetState = [self remoteFindSymbol:"/usr/lib/libsystem_c.dylib"
                                               symbol:"thread_set_state" error:error];
    if (pThreadSetState == 0) return NO;
    uint64_t pSelRegister = [self remoteFindSymbol:"/usr/lib/libobjc.A.dylib"
                                            symbol:"sel_registerName" error:error];
    if (pSelRegister == 0) return NO;
    uint64_t pGetClass = [self remoteFindSymbol:"/usr/lib/libobjc.A.dylib"
                                         symbol:"objc_getClass" error:error];
    if (pGetClass == 0) return NO;
    uint64_t pMsgSend = [self remoteFindSymbol:"/usr/lib/libobjc.A.dylib"
                                       symbol:"objc_msgSend" error:error];
    if (pMsgSend == 0) return NO;

    // 按 AX 的 suspended-thread 序列在 SpringBoard 内开一个受控线程并把 PC 改到 gadget。
    uint64_t threadArgs[4] = {0, 0, 0, 0};
    uint64_t remoteThread = [self remoteCallFunction:pPthreadCreateSuspended args:threadArgs argCount:4 error:error];
    if (remoteThread == 0) return NO;
    uint64_t machThreadArgs[1] = {remoteThread};
    uint64_t machThread = [self remoteCallFunction:pPthreadMachThread args:machThreadArgs argCount:1 error:error];
    if (machThread == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadCreate, @"远程 pthread_mach_thread_np 返回 0");
        }
        return NO;
    }

    uint64_t stateArgs[5] = {machThread, ARM_THREAD_STATE64, 0, 0, 0};
    [self remoteCallFunction:pThreadGetState args:stateArgs argCount:5 error:error];
    // stateArgs[2] 由 remoteCall 回填远程 state 地址；若后端不回填则沿用 AX 的 trojanMem 通道。
    uint64_t remoteState = stateArgs[2];
    if (remoteState == 0) {
        remoteState = self.vtable.remoteAllocate(self.remoteContext, sizeof(axp_thread_state64));
    }
    if (remoteState == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorThreadGetState, @"远程 thread state 缓冲区分配失败");
        }
        return NO;
    }
    [self remoteCallFunction:pThreadSetState args:(uint64_t[]){machThread, ARM_THREAD_STATE64, remoteState, 0, 0}
                    argCount:5 error:error];

    // 在 SpringBoard 内构造 UIWindow 并设成 AX 使用的窗口层级。
    // sel_registerName / objc_getClass / objc_msgSend 全部走远程调用。
    uint64_t selAlloc = 0, selInitFrame = 0, selSetLevel = 0, selMakeVisible = 0;
    uint64_t selArgs[1] = {0};
    const char *names[] = {"alloc", "initWithFrame:", "setWindowLevel:", "makeKeyAndVisible"};
    uint64_t *sels[] = {&selAlloc, &selInitFrame, &selSetLevel, &selMakeVisible};
    for (int i = 0; i < 4; i++) {
        selArgs[0] = self.vtable.remoteAllocate(self.remoteContext, strlen(names[i]) + 1);
        if (selArgs[0] == 0 || !self.vtable.remoteWrite(self.remoteContext, selArgs[0], names[i], strlen(names[i]) + 1)) {
            if (error) {
                *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程写入 selector %s 失败", names[i]);
            }
            return NO;
        }
        *sels[i] = [self remoteCallFunction:pSelRegister args:selArgs argCount:1 error:error];
        if (*sels[i] == 0) return NO;
    }

    selArgs[0] = self.vtable.remoteAllocate(self.remoteContext, strlen("UIWindow") + 1);
    if (selArgs[0] == 0 || !self.vtable.remoteWrite(self.remoteContext, selArgs[0], "UIWindow", strlen("UIWindow") + 1)) {
        if (error) {
            *error = CrossAppError(CrossAppErrorWindowFailed, @"远程写入 UIWindow 类名失败");
        }
        return NO;
    }
    uint64_t windowClass = [self remoteCallFunction:pGetClass args:selArgs argCount:1 error:error];
    if (windowClass == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorWindowFailed, @"SpringBoard 内 objc_getClass(UIWindow) 返回 0");
        }
        return NO;
    }

    uint64_t window = [self remoteCallFunction:pMsgSend args:(uint64_t[]){windowClass, selAlloc} argCount:2 error:error];
    if (window == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorWindowFailed, @"远程 [UIWindow alloc] 返回 0");
        }
        return NO;
    }

    // CGRectZero 以 4 个 double 传入，覆盖整个屏幕由 SpringBoard 自身 bounds 决定。
    uint64_t frameArgs[5] = {window, selInitFrame, 0, 0, 0};
    window = [self remoteCallFunction:pMsgSend args:frameArgs argCount:5 error:error];
    if (window == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorWindowFailed, @"远程 initWithFrame: 返回 0");
        }
        return NO;
    }

    uint64_t levelBits = 0;
    memcpy(&levelBits, &windowLevel, sizeof(double));
    [self remoteCallFunction:pMsgSend args:(uint64_t[]){window, selSetLevel, levelBits} argCount:3 error:error];
    [self remoteCallFunction:pMsgSend args:(uint64_t[]){window, selMakeVisible} argCount:2 error:error];

    self.remoteWindowAddress = window;
    return YES;
}

- (BOOL)removeCrossAppOverlayWithError:(NSError **)error {
    // lara RemoteCall 路径：在主线程把悬浮球从 SpringBoard window 移除。
    if (self.laraRemoteCall != nil && self.remoteBubbleView != 0) {
        RemoteCall *proc = (RemoteCall *)self.laraRemoteCall;
        uint64_t selRemove = remote_sel(proc, "removeFromSuperview");
        uint64_t selPerform = remote_sel(proc, "performSelectorOnMainThread:withObject:waitUntilDone:");
        remote_msg(proc, self.remoteBubbleView, selPerform, selRemove, 0, 1, 0);
        self.remoteBubbleView = 0;
        self.remoteWindowAddress = 0;
        self.axBallDecorRoot = 0;
        self.axBallDecorated = NO;
        return YES;
    }
    if (self.remoteWindowAddress == 0) {
        if (error) {
            *error = CrossAppError(CrossAppErrorUnavailable, @"当前没有已安装的跨 App 窗口");
        }
        return NO;
    }
    uint64_t pMsgSend = [self remoteFindSymbol:"/usr/lib/libobjc.A.dylib" symbol:"objc_msgSend" error:error];
    if (pMsgSend == 0) return NO;
    uint64_t selHidden = 0;
    uint64_t selArgs[1] = {0};
    const char *name = "setHidden:";
    selArgs[0] = self.vtable.remoteAllocate(self.remoteContext, strlen(name) + 1);
    if (selArgs[0] == 0 || !self.vtable.remoteWrite(self.remoteContext, selArgs[0], name, strlen(name) + 1)) {
        if (error) {
            *error = CrossAppError(CrossAppErrorRemoteCallFailed, @"远程写入 setHidden: 失败");
        }
        return NO;
    }
    uint64_t pSelRegister = [self remoteFindSymbol:"/usr/lib/libobjc.A.dylib" symbol:"sel_registerName" error:error];
    if (pSelRegister == 0) return NO;
    selHidden = [self remoteCallFunction:pSelRegister args:selArgs argCount:1 error:error];
    if (selHidden == 0) return NO;
    [self remoteCallFunction:pMsgSend args:(uint64_t[]){self.remoteWindowAddress, selHidden, 1} argCount:3 error:error];
    self.remoteWindowAddress = 0;
    return YES;
}

@end
