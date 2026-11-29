#import "AXHIDTouchManager.h"
#import <dlfcn.h>
#import <syslog.h>
#import <dispatch/dispatch.h>
#import <mach/mach_time.h>
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>
#import <pthread.h>
#import <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#import <UIKit/UIKit.h>

// class extension 必须在文件顶部：下面的 C 静态函数（AXFinishTouch/AXFlushPendingMove 等）
// 通过 sManager.tapHandler / moveHandler 访问这些属性，声明出现太晚会编译失败。
@interface AXHIDTouchManager () {
    _Atomic BOOL _runningAtomic;   // 支撑头文件 readonly running 的原子读写
}
@property (nonatomic, copy) CGPoint (^centerProvider)(void); // 仅 start 时保留引用，不在 HID 线程调用
@property (nonatomic, copy) void (^moveHandler)(CGPoint);
@property (nonatomic, copy) void (^tapHandler)(void);
@end

/*
 * AXHIDTouchManager — 第二次整改版
 *
 * 设计原则（针对审查报告 P0-01..P0-08 / P1-01..P1-07）：
 *  1. HID 原始指针(event/path)只在回调同步栈帧内访问；异步队列只接收 POD 快照，绝不捕获原始指针。
 *  2. path 只用 AX 反汇编确认的构造路径取得；候选无法证实时降级为"无坐标"，不做范围猜测验证。
 *  3. 超时用独立 watchdog dispatch_source 定时检查，带序号隔离，避免队列不回调就永不超时。
 *  4. centerProvider 不等同UI查询：由外部在每次移动成功后写入线程安全的 center 快照(CGPoint 原子结构)。
 *  5. sActive/sManager 等状态只在 stateQueue 访问；异步派发携带 generation，执行前校验。
 *  6. 结束原因独立建模(UP/CANCEL/TIMEOUT/PATHFAIL/STOP)，只有正常 UP 允许 tap。
 *  7. 字段完备性按会话区分三层：API 存在 / 本 event 字段有效 / 本设备语义已验证。
 *  8. MOVE 事件合并，只保留最新快照；DOWN/UP/CANCEL 不丢。
 */

#pragma mark - HID API（函数指针，签名来自 _re/AX_HID_SIGNATURE_FINDINGS.md）

typedef void (*AXHIDRegisterFn)(void *callback);
typedef CGPoint (*AXHIDGetPointFn)(void *event, void *path);
typedef int (*AXIOHIDGetTypeFn)(void *event);
typedef int (*AXIOHIDGetIntegerFn)(void *event, int field);
typedef uint64_t (*AXIOHIDGetSenderIDFn)(void *event);
typedef void *(*AXIOHIDGetChildrenFn)(void *event);
typedef double (*AXIOHIDGetFloatFn)(void *event, int field);

#pragma mark - 常量

static const CGFloat kAXBallRadius          = 45.0;
static const CGFloat kAXDragThreshold       = 8.0;
static const CFTimeInterval kAXTapMaxDuration   = 0.6;
static const NSTimeInterval kAXTouchTimeout     = 0.10;  // watchdog：无新坐标多久结束（松手 lift 帧常缺失，100ms 兜底改善手感）
static const NSTimeInterval kAXMoveDispatchInterval = 1.0/60.0;
static const int kAXEntryLogBudget = 40;
static const int kAXEntryLogBudgetEvidence = 240;   // 证据采集阶段的 ENTRY 预算
static const int kAXFieldLogBudget = 24;
static const int kAXFieldLogBudgetEvidence = 240;   // 证据采集阶段的 FIELDS 预算
static const int kAXErrorLogBudget = 16;
static const int kAXPathLogBudget = 240;   // 证据采集：覆盖数轮 DOWN/MOVE/UP
static const int kAXFloatLogBudget = 120;  // 证据采集：CFLOAT 逐 child 一行，限流

// IOHIDEventField = (type << 16) | field。语义仍需 FIELDS 日志真机校准（P0-08/P1-07）。
static const int kAXDigitizerType              = 0xB;
static const int kAXDigitizerEventMaskField    = (0xB << 16) | 1;
static const int kAXDigitizerTouchField        = (0xB << 16) | 4;
static const int kAXDigitizerStateField        = (0xB << 16) | 5;
static const int kAXDigitizerEventStopBit      = 1 << 3;   // 抬起
static const int kAXDigitizerEventTouchBit     = 1 << 1;
static const int kAXTransducerDown = 1, kAXTransducerMove = 2, kAXTransducerUp = 3;

// route A (BKSHIDEventGetHitTestPointFromDigitizerEventForPathEvent) 的真机坐标单位会在
//   “逻辑点(402x874)” 与 “@3x 物理像素(1206x2622)” 两种量级之间跳变。
// 真机证据 ballleft_center_axhid.log 同一秒两次 DOWN：
//   pt=(189.3,538.0) 与 pt=(568.0,1614.0)  —— 后者/3 完全等于前者，同一物理位置。
// 命中判定与球心快照都用 UIWindow 逻辑点，因此必须先归一化再比较。
//
// 关键教训：早期版本在 HID callback 线程里调 [UIScreen mainScreen]，UIKit 非主线程
// 取值失败（nativeBounds 返回 0），归一化被静默跳过。现改为 start 阶段在调用线程
// 采集后写入静态缓存，callback 只读数值，永不触碰 UIKit。
static CGFloat sScreenScale = 0;
static CGFloat sScreenPtW = 0, sScreenPtH = 0;
static CGFloat sScreenPxW = 0, sScreenPxH = 0;

// 将 raw 坐标归一化到 UIKit 逻辑点：raw 超出逻辑尺寸、且落在物理像素尺寸内 → 除以 scale。
// 仅做等比缩放，不做翻转/旋转（历史日志已证明坐标系方向正确）。
static CGPoint AXNormalizeToPoints(CGPoint raw) {
    CGFloat scale = sScreenScale;
    CGFloat ptW = sScreenPtW, ptH = sScreenPtH;
    CGFloat pxW = sScreenPxW, pxH = sScreenPxH;
    // 兜底：采集未完成时用 iPhone 全系上限（逻辑 440x960，@3x）
    if (!(scale > 1.01)) scale = 3.0;
    if (!(ptW > 0) || !(ptH > 0)) { ptW = 440.0; ptH = 960.0; }
    BOOL beyondPoints = (raw.x > ptW + 1.0 || raw.y > ptH + 1.0);
    BOOL withinPixels = (pxW > 0 && pxH > 0) ? (raw.x <= pxW + 1.0 && raw.y <= pxH + 1.0) : YES;
    if (beyondPoints && withinPixels) {
        return CGPointMake(raw.x / scale, raw.y / scale);
    }
    return raw;
}

#pragma mark - 事件快照（异步边界：只传 POD，不传原始指针）

typedef NS_ENUM(NSInteger, AXHIDEventKind) {
    AXHIDEventKindDown = 0,
    AXHIDEventKindMove,
    AXHIDEventKindUp,
    AXHIDEventKindCancel,
    AXHIDEventKindUnknown
};

typedef NS_ENUM(NSInteger, AXHIDEndReason) {
    AXHIDEndReasonNone = 0,
    AXHIDEndReasonNormalUp,
    AXHIDEndReasonCancel,
    AXHIDEndReasonTimeout,
    AXHIDEndReasonPathFail,
    AXHIDEndReasonStop
};

typedef struct {
    AXHIDEventKind kind;
    CGPoint point;          // 全局坐标（已提取，有限值）
    BOOL hasPoint;
    uint64_t sender;
    uint64_t generation;
    uint64_t sequence;
    uint64_t monotonicMs;   // mach time -> ms
} AXHIDEventSnapshot;

#pragma mark - 三层字段完备性（P0-03）

typedef NS_ENUM(NSInteger, AXHIDFieldTrust) {
    AXHIDFieldTrustNone = 0,       // API 不存在
    AXHIDFieldTrustUnverified,     // API 存在，语义未在设备上验证
    AXHIDFieldTrustVerified        // FIELDS 日志已对齐 DOWN/MOVE/UP
};

#pragma mark - 全局状态（全部只在 stateQueue 访问，除原子句柄/日志句柄）

static dispatch_queue_t sStateQueue = nil;      // 触摸状态机 + 生命周期
static dispatch_queue_t sLogQueue = nil;        // 异步日志
static NSFileHandle *sLogHandle = nil;

static AXHIDRegisterFn sRegister = NULL;
static AXHIDGetPointFn sGetPoint = NULL;
static AXIOHIDGetTypeFn sGetType = NULL;
static AXIOHIDGetIntegerFn sGetInteger = NULL;
static AXIOHIDGetSenderIDFn sGetSenderID = NULL;
static AXIOHIDGetChildrenFn sGetChildren = NULL;
static AXIOHIDGetFloatFn sGetFloat = NULL;
static BOOL sRegisterCalled = NO;
// step31: BKSHIDEventRegisterEventCallback 实测不是幂等。同一进程二次注册后回调彻底静默
// （axhid.log 只有 REGISTER gen=2、零 ENTRY）。AXONCE=1 用于验证"只注册一次"，
// 默认也走一次注册；AXREREG=1 才允许旧行为，便于对照实验。
static BOOL sRegisteredOnce = NO;

// step34: 第二条事件通道。BKS 单例回调在 overlay 注入后彻底静默（build-123/133 实测），
// 这里用 IOHIDEventSystemClient 自建 Mach 端口订阅 digitizer 事件，
// 不共享 BKS 的注册位，可用于判定"是否整进程 HID 投递都被切断"。
typedef struct __IOHIDEvent *AXIOHIDEventRef;
typedef struct __IOHIDEventSystemClient *AXIOHIDClientRef;
typedef AXIOHIDClientRef (*AXHIDClientCreateFn)(CFAllocatorRef);
typedef AXIOHIDClientRef (*AXHIDClientCreateTypeFn)(int, CFAllocatorRef, CFDictionaryRef);
typedef void (*AXHIDClientSetMatchingFn)(AXIOHIDClientRef, CFDictionaryRef);
typedef void (*AXHIDClientRegisterFn)(AXIOHIDClientRef,
                                      void (*)(void *, void *, void *, AXIOHIDEventRef),
                                      void *, void *);
typedef void (*AXHIDClientScheduleFn)(AXIOHIDClientRef, CFRunLoopRef, CFStringRef);

static AXIOHIDClientRef sIOHIDClient = NULL;
static AXHIDClientCreateFn sHIDClientCreate = NULL;
static AXHIDClientCreateTypeFn sHIDClientCreateType = NULL;
static AXHIDClientSetMatchingFn sHIDClientSetMatching = NULL;
static AXHIDClientRegisterFn sHIDClientRegister = NULL;
static AXHIDClientScheduleFn sHIDClientSchedule = NULL;
static BOOL sIOHIDRegistered = NO;
static _Atomic BOOL sIOHIDOnly = NO;   // YES 时 BKS 回调直接让位，避免双通道重复喂状态机

// step37: 从原始 Mach-O 独立逆向确认（Tips SHA256 6192e0f8…460e）：
// AX 的 HID 初始化函数 0x100925480–0x100925680 在 BKSHIDEventRegisterEventCallback 之前
// 连续两次调用 IOHIDEventSystemClientCreateSimpleClient（BL 0x100cd0df4，GOT 0x100d00260，
// import ordinal 73）。BKS 事件回调依赖存活的 IOHID event system client；
// 本地工程此前只做了注册，漏掉这一步。这里补齐，返回值强持有，绝不提前释放。
// AX 调用点：0x100925564 / 0x10092556c（ldr x0,[x22]; bl stub），故用带一个上下文参数的可变签名。
typedef void * (*AXHIDClientCreateSimpleFn)(void *);
static AXHIDClientCreateSimpleFn sCreateSimpleClient = NULL;
static void *sHIDSystemClient = NULL;    // AX 第 1 次 CreateSimpleClient 返回值（强持有）
static void *sHIDSystemClient2 = NULL;   // AX 第 2 次 CreateSimpleClient 返回值（强持有）

static mach_timebase_info_data_t sTimebase;

// —— 跨线程共享标量：callback 线程读、stateQueue 写，全部用原子 ——
// 同步契约：函数指针(sRegister/sGetPoint/... )在 sLifecycleQueue 内、注册发生之前赋值，
// 之后不再改写，callback 可无锁读；下面这些会话标量会随 start/stop 改变，必须原子访问。
static _Atomic BOOL sActive = NO;
static _Atomic uint64_t sGeneration = 0;
static _Atomic int sFieldTrust = AXHIDFieldTrustNone;
static _Atomic BOOL sCallbackAlive = NO;
// path 证据门控：AX 反汇编中 path 来自回调内部构造 [x21+0x10]，不是 a0/a1/a2。
// 默认拒绝使用 a0/a1/a2 候选坐标；只有真机 FIELDS/PATHCAND 日志确认某候选与触点一致后，
// 才由调试入口 ax_acceptPathCandidates 打开。证据不足时必须为 NO。
static _Atomic BOOL sPathCandidateAccepted = NO;
// finger-child 坐标来源开关（路线 C，真机 46126481905 已闭环证实）。
// 与 sPathCandidateAccepted（针对 a0/a1/a2）完全独立；a0/a1/a2 永远不使用。
// 默认 YES；设 AXFINGERCOORD=0 可关闭用于对照。
static _Atomic BOOL sFingerCoordEnabled = YES;
// AXNOHIT=1 调试开关：无球场景下跳过命中半径检查，用于确定性验证状态机闭环。
// 默认 NO，正常启动（含内核注入）不受影响。
static _Atomic BOOL sSkipHitTest = NO;
// 触点连续性标志（callback 线程读写）：上一帧是否有 finger child。
// watchdog 超时结束时需重置，避免"上次拖动的接触态"污染下一次 DOWN 判定。
static _Atomic BOOL sPrevContact = NO;
// 证据采集模式：调用 sGetPoint 探测 a0/a1/a2 并把逐候选坐标写入日志，
// 但绝不送入快照（hasPoint 仍为 NO → PATHFAIL）。采集证据 != 采信证据。默认 NO。
static _Atomic BOOL sEvidenceCapture = NO;
static _Atomic int sEntryBudget;
static _Atomic int sFieldBudget;
static _Atomic int sErrorBudget;
static _Atomic int sPathLogBudget;
static _Atomic int sFloatLogBudget;

// —— 会话内状态（只在 stateQueue 访问）——
static uint64_t sSequence = 0;
static AXHIDTouchManager *sManager = nil;   // weak-ish：stop 时置 nil
static AXHIDEventKind sPhase = AXHIDEventKindUnknown;  // Down/Move=活动中, Unknown=Idle
static CGPoint sDownPoint = {0,0};
static CGPoint sDownCenter = {0,0};
static CGPoint sDragOffset = {0,0};
static uint64_t sDownMonotonicMs = 0;
static uint64_t sLastActivityMs = 0;
static CGFloat sMaxMove = 0;
static uint64_t sPendingMoveSeq = 0;       // MOVE 合并：仅保留最新
static CGPoint sPendingMoveCenter = {0,0};
static BOOL sHasPendingMove = NO;

// —— center 快照：由外部在移动成功后写入；pthread 锁保护 CGPoint 整体 ——
static pthread_mutex_t sCenterLock = PTHREAD_MUTEX_INITIALIZER;
static CGPoint sCenterValue = {0,0};
static BOOL sCenterValid = NO;
static uint64_t sLastMoveFlushMs = 0;

static dispatch_source_t sWatchdog = nil;
static dispatch_queue_t sLifecycleQueue = nil;   // 串行化 start/stop 全生命周期（含 check-then-act）

#pragma mark - 工具

static uint64_t AXNowMs(void) {
    uint64_t t = mach_absolute_time();
    if (sTimebase.denom == 0) mach_timebase_info(&sTimebase);
    return (uint64_t)((t * sTimebase.numer / sTimebase.denom) / 1000000ULL);
}

static void AXHIDLog(NSString *line) {
    syslog(LOG_NOTICE, "[AXHID] %s", line.UTF8String);
    if (!sLogQueue) return;
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    dispatch_async(sLogQueue, ^{
        if (!sLogHandle) return;
        @try {
            [sLogHandle seekToEndOfFile];
            [sLogHandle writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (__unused NSException *e) {}
    });
}

// center 快照：pthread 锁保护 CGPoint 整体（替代不可靠的 seqlock）
static void AXCenterStore(CGPoint p) {
    pthread_mutex_lock(&sCenterLock);
    sCenterValue = p;
    sCenterValid = YES;
    pthread_mutex_unlock(&sCenterLock);
}

static CGPoint AXCenterLoad(BOOL *outValid) {
    pthread_mutex_lock(&sCenterLock);
    CGPoint p = sCenterValue;
    BOOL valid = sCenterValid;
    pthread_mutex_unlock(&sCenterLock);
    if (outValid) *outValid = valid;
    return p;
}

#pragma mark - 状态机（只在 stateQueue 调用）

static void AXResetSession(void) {
    sPhase = AXHIDEventKindUnknown;
    sDownMonotonicMs = 0;
    sMaxMove = 0;
    sLastActivityMs = 0;
    sDownPoint = CGPointMake(NAN, NAN);
    sDownCenter = CGPointMake(NAN, NAN);
    sDragOffset = CGPointMake(0, 0);
    sHasPendingMove = NO;
    sPendingMoveSeq = 0;
    sLastMoveFlushMs = 0;
}

static NSString *AXReasonName(AXHIDEndReason r) {
    switch (r) {
        case AXHIDEndReasonNormalUp: return @"UP";
        case AXHIDEndReasonCancel:   return @"CANCEL";
        case AXHIDEndReasonTimeout:  return @"TIMEOUT";
        case AXHIDEndReasonPathFail: return @"PATHFAIL";
        case AXHIDEndReasonStop:     return @"STOP";
        default: return @"NONE";
    }
}

// 结束触摸：只有 NormalUp 且未拖动且在时限内才允许点击（P1-04）
static void AXCancelWatchdog(void);  // 前向声明
static void AXFinishTouch(CGPoint endPoint, AXHIDEndReason reason, uint64_t gen, uint64_t seq) {
    if (sPhase == AXHIDEventKindUnknown) return;
    BOOL wasDragging = (sPhase == AXHIDEventKindMove && sMaxMove >= kAXDragThreshold);
    CFTimeInterval duration = (AXNowMs() - sDownMonotonicMs) / 1000.0;
    // UP 帧没有坐标（children=0x0），endPoint 为 NaN 会让 dist 变 NaN，
    // 进而 isfinite(dist)=NO 使 tap 永不触发。位移已由 MOVE 阶段的 sMaxMove 记录，
    // 这里对无坐标终点回退到 sDownPoint（dist=0），让"未拖动"的点击能被识别。
    CGPoint effectiveEnd = isfinite(endPoint.x) && isfinite(endPoint.y) ? endPoint : sDownPoint;
    CGFloat dist = hypot(effectiveEnd.x - sDownPoint.x, effectiveEnd.y - sDownPoint.y);
    BOOL allowTap = (reason == AXHIDEndReasonNormalUp) && !wasDragging &&
                    isfinite(dist) && dist < kAXDragThreshold && duration <= kAXTapMaxDuration;

    void (^tap)(void) = sManager.tapHandler;
    uint64_t curGen = atomic_load(&sGeneration);
    if (allowTap && tap && gen == curGen) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&sActive) && gen == atomic_load(&sGeneration) && tap) {
                AXHIDLog([NSString stringWithFormat:@"TAPHANDLER seq=%llu dispatched", (unsigned long long)seq]);
                tap();   // generation 校验（P0-06）
            }
        });
    }
    if (allowTap && !tap) {
        AXHIDLog([NSString stringWithFormat:@"TAPHANDLER seq=%llu DROPPED: tapHandler=nil", (unsigned long long)seq]);
    }
    AXHIDLog([NSString stringWithFormat:@"END seq=%llu gen=%llu reason=%@ dur=%.3f dist=%.1f tap=%d",
              (unsigned long long)seq, (unsigned long long)gen, AXReasonName(reason), duration, dist, allowTap]);
    AXResetSession();
    AXCancelWatchdog();   // 结束后停掉 watchdog，避免空转（下一次 DOWN 会重新 arm）
}

// watchdog：独立定时检查，序号隔离（P0-02）
static void AXArmWatchdog(void) {
    if (sWatchdog) return;
    sWatchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sStateQueue);
    uint64_t gen = atomic_load(&sGeneration);
    dispatch_source_set_timer(sWatchdog,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAXTouchTimeout * NSEC_PER_SEC)),
        (uint64_t)(kAXTouchTimeout * NSEC_PER_SEC),
        (uint64_t)(0.05 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(sWatchdog, ^{
        if (!atomic_load(&sActive) || gen != atomic_load(&sGeneration) || sPhase == AXHIDEventKindUnknown) return;
        uint64_t now = AXNowMs();
        if (now - sLastActivityMs > (uint64_t)(kAXTouchTimeout * 1000.0)) {
            AXHIDLog([NSString stringWithFormat:@"WATCHDOG seq=%llu gen=%llu idle=%llums",
                      (unsigned long long)sSequence, (unsigned long long)gen,
                      (unsigned long long)(now - sLastActivityMs)]);
            atomic_store(&sPrevContact, NO);   // 超时结束：清掉接触态，避免下一次首帧被判成 MOVE
            AXFinishTouch(AXCenterLoad(NULL), AXHIDEndReasonTimeout, gen, sSequence);
        }
    });
    dispatch_resume(sWatchdog);
}

static void AXCancelWatchdog(void) {
    if (sWatchdog) {
        dispatch_source_cancel(sWatchdog);
        sWatchdog = nil;
    }
}

// 处理已提取的 POD 快照（stateQueue）。不接触任何 HID 原始指针。
static void AXFlushPendingMove(void);  // 前向声明：AXHandleSnapshot 内调用
static void AXHandleSnapshot(AXHIDEventSnapshot e) {
    if (!atomic_load(&sActive) || e.generation != atomic_load(&sGeneration)) return;
    atomic_store(&sCallbackAlive, YES);

    if (!e.hasPoint) {
        // UP 帧本身没有坐标（手指抬起时 children=0x0），但必须让它正常结束触摸，
        // 否则拖动结束后状态残留、tap 永不触发。
        if (e.kind == AXHIDEventKindUp) {
            if (sHasPendingMove) AXFlushPendingMove();
            if (sPhase != AXHIDEventKindUnknown) AXFinishTouch(e.point, AXHIDEndReasonNormalUp, e.generation, e.sequence);
            return;
        }
        if (sPhase != AXHIDEventKindUnknown) AXFinishTouch(e.point, AXHIDEndReasonPathFail, e.generation, e.sequence);
        if (atomic_load(&sErrorBudget) > 0) { atomic_fetch_sub(&sErrorBudget, 1); AXHIDLog(@"PATHFAIL no valid coordinate snapshot"); }
        return;
    }
    sLastActivityMs = e.monotonicMs;

    if (e.kind == AXHIDEventKindUp) {
        // UP 前的最后一条 MOVE 必须先 flush，否则球会停在倒数第二个位置（P5）
        if (sHasPendingMove) AXFlushPendingMove();
        if (sPhase != AXHIDEventKindUnknown) AXFinishTouch(e.point, AXHIDEndReasonNormalUp, e.generation, e.sequence);
        return;
    }
    if (e.kind == AXHIDEventKindCancel) {
        if (sHasPendingMove) AXFlushPendingMove();
        if (sPhase != AXHIDEventKindUnknown) AXFinishTouch(e.point, AXHIDEndReasonCancel, e.generation, e.sequence);
        return;
    }

    BOOL centerValid = NO;
    CGPoint center = AXCenterLoad(&centerValid);   // 只读快照，不调用 UIKit（P0-05）
    if (!centerValid) return;   // 中心快照尚未初始化，禁止命中判定

    if (sPhase == AXHIDEventKindUnknown) {
        // P1-02/P0-08：字段语义已验证时只认明确 DOWN；
        //   字段未验证则进入降级模式——用更小的命中内核、且事件类型不能是 Move。
        //   降级模式是"待真机 FIELDS 日志校准前的临时策略"，日志中显式标记。
        // P4：Unknown 事件一律不得启动触摸（无论字段信任级别）
        if (e.kind == AXHIDEventKindUnknown) return;
        BOOL confirmedDown = (e.kind == AXHIDEventKindDown);
        if (!confirmedDown) return;   // 只认明确 DOWN，Hover/Move/未知一律拒绝
        BOOL verified = (atomic_load(&sFieldTrust) == AXHIDFieldTrustVerified);
        if (!atomic_load(&sSkipHitTest)) {
            CGFloat hitRadius = verified ? kAXBallRadius : (kAXBallRadius * 0.6);
            CGFloat dx = e.point.x - center.x, dy = e.point.y - center.y;
            if (dx*dx + dy*dy > hitRadius*hitRadius) {
                // 命中拒绝诊断：打印触点 vs 球心快照 vs 距离，一次性定位坐标/球位映射问题。
                // 限流：只在每个 generation 的前 3 次拒绝打印，避免高频 MOVE 刷屏。
                static uint64_t sLastRejectGen = 0;
                static int sRejectCount = 0;
                if (e.generation != sLastRejectGen) { sLastRejectGen = e.generation; sRejectCount = 0; }
                if (sRejectCount++ < 3) {
                    AXHIDLog([NSString stringWithFormat:@"HITREJECT pt=(%.1f,%.1f) center=(%.1f,%.1f) d=(%.1f,%.1f) r=%.1f kind=%d",
                              e.point.x, e.point.y, center.x, center.y, dx, dy, hitRadius, (int)e.kind]);
                }
                return;
            }
        }

        sSequence++;
        sPhase = AXHIDEventKindDown;
        sDownPoint = e.point;
        sDownCenter = center;
        sDownMonotonicMs = e.monotonicMs;
        sLastActivityMs = e.monotonicMs;
        sMaxMove = 0;
        sDragOffset = CGPointMake(center.x - e.point.x, center.y - e.point.y);
        AXArmWatchdog();
        AXHIDLog([NSString stringWithFormat:@"DOWN seq=%llu center=(%.1f,%.1f) pt=(%.1f,%.1f) kind=%d trust=%d degraded=%d sender=%llu",
                  (unsigned long long)sSequence, center.x, center.y, e.point.x, e.point.y,
                  (int)e.kind, (int)atomic_load(&sFieldTrust), !verified, (unsigned long long)e.sender]);
        return;
    }

    CGFloat move = hypot(e.point.x - sDownPoint.x, e.point.y - sDownPoint.y);
    if (move > sMaxMove) sMaxMove = move;
    if (sPhase == AXHIDEventKindDown && sMaxMove >= kAXDragThreshold) {
        sPhase = AXHIDEventKindMove;
        AXHIDLog([NSString stringWithFormat:@"DRAG seq=%llu maxMove=%.1f", (unsigned long long)sSequence, sMaxMove]);
    }
    if (sPhase == AXHIDEventKindMove) {
        sPendingMoveCenter = CGPointMake(e.point.x + sDragOffset.x, e.point.y + sDragOffset.y);
        sPendingMoveSeq = sSequence;
        sHasPendingMove = YES;   // MOVE 合并：只保留最新（P1-01）
        // 60Hz 限频：到点才把合并后的最新 MOVE 派发出去（P1-01）
        uint64_t now = AXNowMs();
        if (now - sLastMoveFlushMs >= (uint64_t)(kAXMoveDispatchInterval * 1000.0)) {
            sLastMoveFlushMs = now;
            AXFlushPendingMove();
        }
    }
}

// 把合并后的 MOVE 派发到主线程（携带 generation 校验）
static void AXFlushPendingMove(void) {
    if (!sHasPendingMove) return;
    uint64_t gen = atomic_load(&sGeneration), seq = sPendingMoveSeq;
    CGPoint target = sPendingMoveCenter;
    sHasPendingMove = NO;

    void (^moveBlock)(CGPoint) = sManager.moveHandler;
    if (!moveBlock || gen != atomic_load(&sGeneration)) return;
    // 不在此处写 center 快照：命中判定用的 center 必须由外部在"远程 setFrame 成功后"更新
    // （见 ax_updateCenterSnapshot），避免本地快照领先于真实窗口位置（P0-05 / P1-04）。
    dispatch_async(dispatch_get_main_queue(), ^{
        if (atomic_load(&sActive) && gen == atomic_load(&sGeneration) && moveBlock) {
            if (AXNowMs() % 6 == 0) { // 低频采样日志
                AXHIDLog([NSString stringWithFormat:@"MOVEAPPLY seq=%llu target=(%.1f,%.1f)",
                          (unsigned long long)seq, target.x, target.y]);
            }
            moveBlock(target);
        }
    });
}

#pragma mark - HID callback（同步提取 POD -> 异步只传快照）

// 证据采集专用：从合法 IOHIDEvent 派生 finger child，记录坐标证据。
// 纪律：本函数只写日志，绝不写 AXHIDEventSnapshot.hasPoint，门控保持 NO。
// 路线 C：IOHIDEventGetFloatValue(child, (11<<16)|n) 枚举（零 BKS path 调用，崩溃风险最低）。
// 路线 A：IOHIDEventGetType(child)==0xb 后调用 BKS GetHitTestPoint(event, child)；
//         需 AXPATH_A=1 显式打开，避免在 CHILDAPI 返回类型未确认前调用 BKS。
static void AXEvidenceProbeChildren(void *event, uint64_t sender, int kind) {
    if (!sGetChildren) return;
    void *kids = sGetChildren(event);
    CFTypeID tid = kids ? CFGetTypeID((CFTypeRef)kids) : 0;
    BOOL isArray = (tid == CFArrayGetTypeID());
    if (atomic_load(&sFloatLogBudget) > 0) {
        atomic_fetch_sub(&sFloatLogBudget, 1);
        AXHIDLog([NSString stringWithFormat:@"CHILDAPI kid=%p typeID=%llu isArray=%d count=%lu kind=%d sender=%llu",
                  kids, (unsigned long long)tid, isArray,
                  isArray ? (unsigned long)CFArrayGetCount((CFArrayRef)kids) : 0UL,
                  kind, (unsigned long long)sender]);
    }
    if (!isArray) return;   // 返回类型与预期不符，不冒险解引用

    CFArrayRef arr = (CFArrayRef)kids;
    CFIndex count = CFArrayGetCount(arr);
    if (count > 8) count = 8;   // 多触点上限，防止日志爆炸
    BOOL routeA = (getenv("AXPATH_A") != NULL && strcmp(getenv("AXPATH_A"), "1") == 0);

    for (CFIndex i = 0; i < count; i++) {
        void *child = (void *)CFArrayGetValueAtIndex(arr, i);
        if (!child) continue;
        int childType = sGetType ? sGetType(child) : -1;

        if (atomic_load(&sFloatLogBudget) > 0 && sGetFloat) {
            atomic_fetch_sub(&sFloatLogBudget, 1);
            NSMutableString *vals = [NSMutableString string];
            for (int n = 0; n < 32; n++) {
                double v = sGetFloat(child, (0xB << 16) | n);
                if (isfinite(v) && v != 0.0) {
                    if (vals.length) [vals appendString:@" "];
                    [vals appendFormat:@"%d:%.2f", n, v];
                }
            }
            AXHIDLog([NSString stringWithFormat:@"CFLOAT i=%ld child=%p type=%d kind=%d vals=[%@] sender=%llu",
                      (long)i, child, childType, kind, vals, (unsigned long long)sender]);
        }

        if (routeA && childType == kAXDigitizerType && sGetPoint) {
            if (atomic_load(&sPathLogBudget) > 0) {
                atomic_fetch_sub(&sPathLogBudget, 1);
                CGPoint p = sGetPoint(event, child);
                AXHIDLog([NSString stringWithFormat:@"PATHA i=%ld child=%p type=%d pt=(%.1f,%.1f) kind=%d sender=%llu",
                          (long)i, child, childType, p.x, p.y, kind, (unsigned long long)sender]);
            }
        }
    }
}

// 真机 46126481905 闭环证实的坐标来源：finger child 的 float n=0(X)/n=1(Y)。
// 在 callback 同步栈帧内调用；输出 POD。返回是否有有效触点坐标。
// 零 BKS path 调用，不触碰 a0/a1/a2（那组参数已崩溃证实不可用）。
// 判据（真机 mask=0/touch=3/state=0 恒定的情况下唯一可靠）：
//   有 type==11 的 finger child 且坐标有效 → 触点存在（DOWN 或 MOVE）
//   无 children（kid=0x0）→ 触点抬起（UP）
static BOOL AXFingerCoordinate(void *event, CGPoint *outPoint, AXHIDEventKind *outKind) {
    *outKind = AXHIDEventKindUnknown;
    // AXPATH_A=1：用 AX 原版同款 BKS GetHitTestPoint(event, fingerChild) 取屏幕全局坐标。
    // 完整链（内核注入）下 route C 的 float n=0/1 语义会失效（实测恒定 14.3,808），
    // 路线 A 是权威坐标源，优先使用；未开启时保持原 route C 行为不变。
    static int sRouteA = -1;
    if (sRouteA < 0) {
        const char *v = getenv("AXPATH_A");
        sRouteA = (v && strcmp(v, "1") == 0) ? 1 : 0;
    }
    BOOL routeA = (sRouteA == 1 && sGetPoint != NULL);
    if (!atomic_load(&sFingerCoordEnabled) || !sGetChildren || !sGetType) return NO;
    if (!routeA && !sGetFloat) return NO;

    void *kids = sGetChildren(event);
    BOOL hasContact = NO;
    if (kids && CFGetTypeID((CFTypeRef)kids) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)kids;
        CFIndex n = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < n && i < 8; i++) {
            void *child = (void *)CFArrayGetValueAtIndex(arr, i);
            if (!child) continue;
            if (sGetType(child) != kAXDigitizerType) continue;   // 只认 type==11 finger
            double x = NAN, y = NAN;
            if (routeA) {
                // 合法 finger child 作为 path，走 BKS 全局坐标 API（与 AX 0x10092cd40 同款）。
                CGPoint gp = sGetPoint(event, child);
                x = gp.x; y = gp.y;
            } else {
                x = sGetFloat(child, (0xB << 16) | 0);
                y = sGetFloat(child, (0xB << 16) | 1);
            }
            if (!isfinite(x) || !isfinite(y)) continue;
            if (x < 0 || y < 0 || x > 4096 || y > 4096) continue; // 合理范围护栏
            // 关键修复：route A/C raw 坐标单位会在逻辑点与 @3x 像素间跳变，
            // 统一归一化到 UIKit 逻辑点后再送入命中判定（与球心快照同坐标系）。
            CGPoint normalized = AXNormalizeToPoints(CGPointMake((CGFloat)x, (CGFloat)y));
            *outPoint = normalized;
            hasContact = YES;
            break;   // 单指：取第一个合法 finger；多指扩展时这里可改为数组
        }
    }

    BOOL prev = atomic_load(&sPrevContact);
    atomic_store(&sPrevContact, hasContact);

    if (!hasContact) {
        *outKind = prev ? AXHIDEventKindUp : AXHIDEventKindUnknown;
        return NO;   // UP 帧没有坐标，hasPoint=NO；但 kind=Up 让状态机正常结束
    }
    *outKind = prev ? AXHIDEventKindMove : AXHIDEventKindDown;
    return YES;
}

static void axhid_callback(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5) {
    // step34: AXIOHID=1 时由 IOHIDEventSystemClient 通道接管，BKS 回调直接返回。
    if (atomic_load(&sIOHIDOnly)) return;
    // callback 线程只读原子标量；函数指针在注册前一次性赋值、之后不变，无锁读安全。
    if (!atomic_load(&sActive) || !sGetPoint) return;

    // 心跳诊断：只要 callback 被系统调到就计数（在 digitizer type 过滤之前），
    // 每 30 次打一条 TOTAL 日志。用于区分"callback 完全没触发" vs "触发但事件被过滤"。
    {
        static _Atomic int sCallbackHits = 0;
        int hits = atomic_fetch_add(&sCallbackHits, 1) + 1;
        if (hits == 1 || hits % 30 == 0) {
            AXHIDLog([NSString stringWithFormat:@"CALLBACK_HITS=%d type=%d",
                      hits, (sGetType ? sGetType(a3) : -1)]);
        }
    }

    void *event = a3;                       // 静态确认：x3 = event
    if (!event || (sGetType && sGetType(event) != kAXDigitizerType)) return;
    if (!atomic_load(&sCallbackAlive)) {
        atomic_store(&sCallbackAlive, YES);
        // 独立验证证据：callback 真实触发一次（与 ENTRY/FIELDS 预算无关，不受限流丢弃）。
        AXHIDLog(@"CALLBACK_ALIVE first digitizer event reached HID callback");
    }

    uint64_t gen = atomic_load(&sGeneration);

    // —— 同步栈帧内完成所有原始指针访问 ——
    uint64_t sender = sGetSenderID ? sGetSenderID(event) : 0;
    int mask = 0, touch = 0, state = -1;
    if (sGetInteger && atomic_load(&sFieldTrust) != AXHIDFieldTrustNone) {
        mask  = sGetInteger(event, kAXDigitizerEventMaskField);
        touch = sGetInteger(event, kAXDigitizerTouchField);
        state = sGetInteger(event, kAXDigitizerStateField);
    }

    if (atomic_load(&sEntryBudget) > 0) {
        atomic_fetch_sub(&sEntryBudget, 1);
        AXHIDLog([NSString stringWithFormat:@"ENTRY a0=%p a1=%p a2=%p ev=%p sender=%llu mask=0x%x touch=%d state=%d children=%p",
                  a0, a1, a2, event, (unsigned long long)sender, mask, touch, state,
                  sGetChildren ? sGetChildren(event) : NULL]);
    }
    if (atomic_load(&sFieldBudget) > 0 && sGetInteger) {
        atomic_fetch_sub(&sFieldBudget, 1);
        AXHIDLog([NSString stringWithFormat:@"FIELDS sender=%llu mask=0x%x touch=%d state=%d",
                  (unsigned long long)sender, mask, touch, state]);
    }

    // 事件类型判定（字段不可用时降级 Unknown，交由 watchdog + 球心命中兜底）
    AXHIDEventKind kind = AXHIDEventKindUnknown;
    if (state == kAXTransducerUp || (mask & kAXDigitizerEventStopBit) != 0) kind = AXHIDEventKindUp;
    else if (state == kAXTransducerDown ||
             ((mask & kAXDigitizerEventTouchBit) != 0 && state != kAXTransducerMove)) kind = AXHIDEventKindDown;
    else if (state == kAXTransducerMove) kind = AXHIDEventKindMove;

    // P4 证据门控 + 证据采集（2026-11-28 崩溃止血修订）：
    //   a0/a1/a2 不是合法的 BKSHIDDigitizerPathEvent。AX 静态反汇编
    //   (AX_HID_SIGNATURE_FINDINGS.md §1.3) 确认 path 来自回调内部构造对象
    //   [x21+0x10]，与回调参数 a0/a1/a2 无静态绑定关系。
    //   真机证据：VantaHUD-2026-11-28-143417.ips
    //   BKSHIDEventGetHitTestPointFromDigitizerEventForPathEvent(event, a2)
    //   内部解引用 path 子事件读到 0x4，触发 EXC_BAD_ACCESS(KERN_INVALID_ADDRESS)，
    //   栈顶 IOHIDEventGetType+0x4 / _BKSHIDEventGetSubEventInfo...PathEvent+0x4c。
    //   因此无论 accepted / capturing，都禁止把 a0/a1/a2 传给 sGetPoint。
    //   本阶段只保留字段级 ENTRY/FIELDS 采集（event=x3 合法；sGetType/sGetInteger/
    //   sGetSenderID/sGetChildren 均为安全只读调用）。坐标 path 提取改为
    //   children 来源后另起独立验证，当前 path 采信继续关闭。
    BOOL accepted = atomic_load(&sPathCandidateAccepted);
    BOOL capturing = atomic_load(&sEvidenceCapture);
    CGPoint chosen = CGPointMake(NAN, NAN);
    BOOL hasPoint = NO;
    // 真机证实的 finger-child 坐标来源（独立于 a0/a1/a2 门控）；
    // 同时用"有无 finger child"覆盖 state/mask 判定出 DOWN/MOVE/UP。
    AXHIDEventKind fingerKind = AXHIDEventKindUnknown;
    BOOL fingerHasPoint = AXFingerCoordinate(event, &chosen, &fingerKind);
    if (fingerKind != AXHIDEventKindUnknown) kind = fingerKind;
    hasPoint = fingerHasPoint;
    if (capturing && atomic_load(&sFloatLogBudget) > 0 && fingerKind != AXHIDEventKindUnknown) {
        atomic_fetch_sub(&sFloatLogBudget, 1);
        AXHIDLog([NSString stringWithFormat:@"FINGER kind=%d hasPoint=%d pt=(%.1f,%.1f) (drives state machine)",
                  (int)kind, hasPoint, chosen.x, chosen.y]);
    }
    if (capturing && atomic_load(&sPathLogBudget) > 0) {
        atomic_fetch_sub(&sPathLogBudget, 1);
        AXHIDLog([NSString stringWithFormat:@"PATHCAND SKIPPED kind=%d sender=%llu a0=%p a1=%p a2=%p children=%p (a0/a1/a2 are not valid path; crash-gated; accepted=%d)",
                  (int)kind, (unsigned long long)sender, a0, a1, a2,
                  sGetChildren ? sGetChildren(event) : NULL, accepted]);
    }
    if (capturing) {
        AXEvidenceProbeChildren(event, sender, (int)kind);
    }

    AXHIDEventSnapshot snap;
    snap.kind = kind;
    snap.point = chosen;
    snap.hasPoint = hasPoint;
    snap.sender = sender;
    snap.generation = gen;
    snap.sequence = atomic_load(&sGeneration); // 仅日志用途；状态序号由 stateQueue 的 sSequence 决定
    snap.monotonicMs = AXNowMs();

    if (!atomic_load(&sPathCandidateAccepted) && atomic_load(&sErrorBudget) > 0) {
        atomic_fetch_sub(&sErrorBudget, 1);
        AXHIDLog(@"PATH GATED OFF: a0/a1/a2 candidates rejected (no static evidence)");
    }

    // 异步边界：只传 POD 快照，不捕获 event/path/a0..a5（P0-01）
    AXHIDEventSnapshot copy = snap;
    dispatch_async(sStateQueue, ^{ AXHandleSnapshot(copy); });
}

#pragma mark - AXHIDTouchManager

@implementation AXHIDTouchManager

+ (instancetype)sharedManager {
    static dispatch_once_t once; static AXHIDTouchManager *m = nil;
    dispatch_once(&once, ^{ m = [[AXHIDTouchManager alloc] init]; });
    return m;
}

// 原子支撑 readonly 属性；避免 running 在调用线程与 stateQueue 之间的非原子竞争。
- (BOOL)running { return atomic_load(&_runningAtomic); }
- (void)setRunning:(BOOL)running { atomic_store(&_runningAtomic, running); }

- (instancetype)init {
    self = [super init];
    if (self) {
        static dispatch_once_t qOnce;
        dispatch_once(&qOnce, ^{
            mach_timebase_info(&sTimebase);
            sStateQueue = dispatch_queue_create("com.vantahud.hid.state", DISPATCH_QUEUE_SERIAL);
            sLifecycleQueue = dispatch_queue_create("com.vantahud.hid.lifecycle", DISPATCH_QUEUE_SERIAL);
            // 给 lifecycle 队列打 specific 标记，供 start/stop 检测"是否已在队列内"。
            {
                static const char *kLifecycleKey = "com.vantahud.hid.lifecycle";
                dispatch_queue_set_specific(sLifecycleQueue, kLifecycleKey, (void *)kLifecycleKey, NULL);
            }
            sLogQueue = dispatch_queue_create("com.vantahud.hid.log", DISPATCH_QUEUE_SERIAL);
            NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *path = [doc stringByAppendingPathComponent:@"axhid.log"];
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            sLogHandle = [NSFileHandle fileHandleForWritingAtPath:path];
            AXCenterStore(CGPointMake(-1000, -1000));
        });
    }
    return self;
}

// 外部（CrossAppOverlayController）在每次 setFrame 成功后调用，写入线程安全 center 快照。
- (void)ax_updateCenterSnapshot:(CGPoint)center {
    AXCenterStore(center);
}

// step39: SpringBoard scoped callback 触点喂入。共享 buffer 轮询拿到全局触点后调用，
// 构造成标准 snapshot 送进同一 sStateQueue 状态机，复用 DOWN/MOVE/UP 命中、拖动、tap 判定。
- (void)ax_feedRemoteTouchX:(CGFloat)x y:(CGFloat)y down:(BOOL)down up:(BOOL)up {
    if (!atomic_load(&sActive)) return;
    AXHIDEventSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    if (up) {
        snap.kind = AXHIDEventKindUp;
        snap.hasPoint = YES;              // SpringBoard callback 的 UP 也带最后坐标
    } else if (down) {
        snap.kind = AXHIDEventKindDown;
        snap.hasPoint = YES;
    } else {
        snap.kind = AXHIDEventKindMove;
        snap.hasPoint = YES;
    }
    snap.point = CGPointMake(x, y);
    snap.sender = 0;
    snap.generation = atomic_load(&sGeneration);
    snap.sequence = 0;
    snap.monotonicMs = AXNowMs();
    AXHIDEventSnapshot copy = snap;
    dispatch_async(sStateQueue, ^{ AXHandleSnapshot(copy); });
}

// 调试入口：仅在真机 FIELDS/PATHCAND 日志确认 a0/a1/a2 候选中某一个就是真实触点 path 后调用。
// 默认 NO（证据不足时拒绝使用候选坐标）；开启后仍要求"唯一候选有效"才采信。
- (void)ax_acceptPathCandidates:(BOOL)accept {
    atomic_store(&sPathCandidateAccepted, accept);
    AXHIDLog([NSString stringWithFormat:@"PATHCAND gate %@", accept ? @"ON" : @"OFF"]);
}

// 证据采集入口：只探测并记录 a0/a1/a2 候选坐标，不采信、不改变状态机输出。
// 默认 NO；在真机采集 FIELDS/PATHCAND 证据阶段开启，证据达标后再调用 ax_acceptPathCandidates:。
- (void)ax_setEvidenceCapture:(BOOL)enabled {
    atomic_store(&sEvidenceCapture, enabled);
    if (enabled) {
        atomic_store(&sPathLogBudget, kAXPathLogBudget);
        atomic_store(&sEntryBudget, kAXEntryLogBudgetEvidence);
        atomic_store(&sFieldBudget, kAXFieldLogBudgetEvidence);
        atomic_store(&sFloatLogBudget, kAXFloatLogBudget);
    } else {
        atomic_store(&sEntryBudget, kAXEntryLogBudget);
        atomic_store(&sFieldBudget, kAXFieldLogBudget);
    }
    AXHIDLog([NSString stringWithFormat:@"PATHCAND evidence capture %@", enabled ? @"ON" : @"OFF"]);
}

// 只读诊断快照：全部为原子量读取，不触碰会话内非线程安全状态。
- (NSDictionary<NSString *, id> *)ax_diagnosticSnapshot {
    return @{
        @"running":       @(atomic_load(&sActive) ? 1 : 0),
        @"callbackAlive": @(atomic_load(&sCallbackAlive) ? 1 : 0),
        @"generation":    @(atomic_load(&sGeneration)),
        @"fieldTrust":    @(atomic_load(&sFieldTrust)),
        @"evidence":      @(atomic_load(&sEvidenceCapture) ? 1 : 0),
        @"pathGate":      @(atomic_load(&sPathCandidateAccepted) ? 1 : 0),
        @"fingerCoord":   @(atomic_load(&sFingerCoordEnabled) ? 1 : 0),
    };
}

// step34: IOHID 通道回调，由 main runloop 调用。所有原始指针只在本帧内使用，
// 输出 POD 快照后交给 sStateQueue，与 BKS 通道共用同一套状态机。
static void axhid_iohid_callback(void *target, void *refcon, void *sender, AXIOHIDEventRef event) {
    if (!atomic_load(&sActive) || !event || !sGetType) return;
    if (sGetType((void *)event) != kAXDigitizerType) return;

    static _Atomic int sIOHIDHits = 0;
    int hits = atomic_fetch_add(&sIOHIDHits, 1) + 1;
    if (hits == 1 || hits % 60 == 0) {
        AXHIDLog([NSString stringWithFormat:@"IOHID_HITS=%d", hits]);
    }

    CGPoint point = CGPointMake(NAN, NAN);
    BOOL hasPoint = NO;
    BOOL stopBit = NO;
    void *kids = sGetChildren ? sGetChildren((void *)event) : NULL;
    if (kids && CFGetTypeID((CFTypeRef)kids) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)kids;
        CFIndex n = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < n && i < 8; i++) {
            void *child = (void *)CFArrayGetValueAtIndex(arr, i);
            if (!child || sGetType(child) != kAXDigitizerType) continue;
            double x = sGetFloat ? sGetFloat(child, (0xB << 16) | 0) : NAN;
            double y = sGetFloat ? sGetFloat(child, (0xB << 16) | 1) : NAN;
            if (!isfinite(x) || !isfinite(y)) continue;
            if (x < 0 || y < 0 || x > 4096 || y > 4096) continue;
            point = AXNormalizeToPoints(CGPointMake((CGFloat)x, (CGFloat)y));
            hasPoint = YES;
            if (sGetInteger) {
                int mask = sGetInteger(child, kAXDigitizerEventMaskField);
                if ((mask & kAXDigitizerEventStopBit) != 0) stopBit = YES;
            }
            break;
        }
    }

    BOOL prev = atomic_load(&sPrevContact);
    AXHIDEventKind kind = AXHIDEventKindUnknown;
    if (hasPoint) {
        kind = stopBit ? AXHIDEventKindUp : (prev ? AXHIDEventKindMove : AXHIDEventKindDown);
    } else if (prev) {
        kind = AXHIDEventKindUp;
    } else {
        return;
    }
    atomic_store(&sPrevContact, hasPoint && !stopBit);

    AXHIDEventSnapshot snap;
    snap.kind = kind;
    snap.point = point;
    snap.hasPoint = hasPoint;
    snap.sender = sGetSenderID ? sGetSenderID((void *)event) : 0;
    snap.generation = atomic_load(&sGeneration);
    snap.sequence = snap.generation;
    snap.monotonicMs = AXNowMs();
    dispatch_async(sStateQueue, ^{ AXHandleSnapshot(snap); });
}

// step34: 建立 IOHIDEventSystemClient 订阅。AXIOHID=1 时启用，
// 启用后 BKS 回调让位（sIOHIDOnly），避免两条通道重复喂状态机。
- (BOOL)ax_startIOHIDMonitor {
    if (sIOHIDRegistered) return YES;
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!iokit) iokit = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!iokit) {
        AXHIDLog([NSString stringWithFormat:@"IOHID dlopen failed: %s", dlerror()]);
        return NO;
    }
    sHIDClientCreate = (AXHIDClientCreateFn)dlsym(iokit, "IOHIDEventSystemClientCreate");
    sHIDClientCreateType = (AXHIDClientCreateTypeFn)dlsym(iokit, "IOHIDEventSystemClientCreateWithType");
    sHIDClientSetMatching = (AXHIDClientSetMatchingFn)dlsym(iokit, "IOHIDEventSystemClientSetMatching");
    sHIDClientRegister = (AXHIDClientRegisterFn)dlsym(iokit, "IOHIDEventSystemClientRegisterEventCallback");
    sHIDClientSchedule = (AXHIDClientScheduleFn)dlsym(iokit, "IOHIDEventSystemClientScheduleWithRunLoop");
    if (!sHIDClientCreate || !sHIDClientRegister || !sHIDClientSchedule) {
        AXHIDLog([NSString stringWithFormat:@"IOHID dlsym missing create=%p reg=%p sched=%p",
                  sHIDClientCreate, sHIDClientRegister, sHIDClientSchedule]);
        return NO;
    }

    sIOHIDClient = sHIDClientCreate ? sHIDClientCreate(kCFAllocatorDefault) : NULL;
    if (!sIOHIDClient && sHIDClientCreateType) {
        // kIOHIDEventSystemClientTypeMonitor = 2
        sIOHIDClient = sHIDClientCreateType(2, kCFAllocatorDefault, NULL);
    }
    if (!sIOHIDClient) {
        AXHIDLog(@"IOHID client create failed (both Create and CreateWithType)");
        return NO;
    }
    if (sHIDClientSetMatching) {
        const void *keys[] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        int page = 0x0D, usage = 0x04;
        CFNumberRef nPage = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page);
        CFNumberRef nUsage = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage);
        const void *vals[] = { nPage, nUsage };
        CFDictionaryRef matching = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 2,
                                                      &kCFTypeDictionaryKeyCallBacks,
                                                      &kCFTypeDictionaryValueCallBacks);
        sHIDClientSetMatching(sIOHIDClient, matching);
        CFRelease(matching);
        CFRelease(nPage);
        CFRelease(nUsage);
    }
    sHIDClientRegister(sIOHIDClient, axhid_iohid_callback, NULL, NULL);
    sHIDClientSchedule(sIOHIDClient, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    sIOHIDRegistered = YES;
    AXHIDLog([NSString stringWithFormat:@"IOHID client=%p register=1 schedule=main", sIOHIDClient]);
    return YES;
}

- (BOOL)startWithCenterProvider:(CGPoint (^)(void))centerProvider
                    moveHandler:(void (^)(CGPoint))moveHandler
                     tapHandler:(void (^)(void))tapHandler {
    // 整个 start（check-then-act + dlsym + 注册）在 sLifecycleQueue 串行，消除并发重复初始化。
    // queue-specific 防止从队列自身调用时 dispatch_sync 死锁。
    static const char *kLifecycleKey = "com.vantahud.hid.lifecycle";
    if (dispatch_get_specific(kLifecycleKey) == NULL) {
        // 屏幕参数必须在调用线程（通常是主线程）采集：HID callback 线程调 UIKit 会拿到 0。
        // 采集失败时 AXNormalizeToPoints 会退回 iPhone 全系上限兜底。
        UIScreen *scr = [UIScreen mainScreen];
        if (scr) {
            CGFloat sc = scr.scale;
            CGRect b = scr.bounds;
            CGRect nb = scr.nativeBounds;
            if (sc > 1.01) sScreenScale = sc;
            if (b.size.width > 0 && b.size.height > 0) {
                sScreenPtW = b.size.width; sScreenPtH = b.size.height;
            }
            if (nb.size.width > 0 && nb.size.height > 0) {
                sScreenPxW = nb.size.width; sScreenPxH = nb.size.height;
            }
            AXHIDLog([NSString stringWithFormat:@"SCREEN scale=%.2f pt=%.0fx%.0f px=%.0fx%.0f",
                      sScreenScale, sScreenPtW, sScreenPtH, sScreenPxW, sScreenPxH]);
        }
        __block BOOL result = NO;
        dispatch_sync(sLifecycleQueue, ^{
            result = [self startWithCenterProvider:centerProvider
                                      moveHandler:moveHandler
                                       tapHandler:tapHandler];
        });
        return result;
    }
    // 不能因 running=YES 早退。两个真实场景要求每次 start 都强制重挂：
    //  1) 内核利用（DarkSword pe()）会在 SpringBoard/BackBoardServices 侧重置 BKS
    //     回调注册状态，App 侧无法感知；只有重新调用 sRegister 才能恢复 callback。
    //  2) AXEVIDENCE=1 的独立采集入口会先用空 handler 注册一次；完整链内核完成后
    //     第二次 start 带真实 move/tap handler，必须覆盖采集模式的空 handler，
    //     否则球显示正常但点击/拖动永远无响应。
    // BKSHIDEventRegisterEventCallback 对同一 callback 幂等，重复注册安全；
    // sLifecycleQueue 已把 start 串行化，不存在并发重复初始化。

    void *bbs = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    if (!bbs) { AXHIDLog([NSString stringWithFormat:@"dlopen BBS failed: %s", dlerror()]); return NO; }
    AXHIDRegisterFn reg = (AXHIDRegisterFn)dlsym(bbs, "BKSHIDEventRegisterEventCallback");
    AXHIDGetPointFn point = (AXHIDGetPointFn)dlsym(bbs, "BKSHIDEventGetHitTestPointFromDigitizerEventForPathEvent");
    AXIOHIDGetTypeFn typ = (AXIOHIDGetTypeFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
    AXIOHIDGetIntegerFn integer = (AXIOHIDGetIntegerFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetIntegerValue");
    AXIOHIDGetSenderIDFn snd = (AXIOHIDGetSenderIDFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetSenderID");
    AXIOHIDGetChildrenFn kids = (AXIOHIDGetChildrenFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetChildren");
    AXIOHIDGetFloatFn flt = (AXIOHIDGetFloatFn)dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    // step37: 补齐 AX 注册前的关键一步。IOHIDEventSystemClientCreateSimpleClient 在 IOKit lib 中。
    sCreateSimpleClient = (AXHIDClientCreateSimpleFn)
        dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreateSimpleClient");
    if (!reg || !point) {
        AXHIDLog([NSString stringWithFormat:@"dlsym failed reg=%p point=%p type=%p int=%p sender=%p err=%s",
                  reg, point, typ, integer, snd, dlerror()]);
        return NO;
    }

    // 调试开关：AXNOHIT=1 跳过命中半径（无球场景验证状态机）；默认关闭。
    const char *noHit = getenv("AXNOHIT");
    atomic_store(&sSkipHitTest, (noHit != NULL && strcmp(noHit, "1") == 0));

    self.centerProvider = centerProvider;
    self.moveHandler = moveHandler;
    self.tapHandler = tapHandler;

    // 先赋值函数指针（callback 无锁读），再激活会话；注册放最后，确保回调触发时状态已就绪。
    sRegister = reg; sGetPoint = point; sGetType = typ;
    sGetInteger = integer; sGetSenderID = snd; sGetChildren = kids;
    sGetFloat = flt;

    uint64_t newGen = atomic_load(&sGeneration) + 1;
    dispatch_sync(sStateQueue, ^{
        atomic_store(&sGeneration, newGen);
        atomic_store(&sActive, YES);
        sManager = self;
        sPhase = AXHIDEventKindUnknown;
        sSequence = 0;
        atomic_store(&sFieldTrust, integer ? AXHIDFieldTrustUnverified : AXHIDFieldTrustNone);
        atomic_store(&sCallbackAlive, NO);
        // 采集开关在 start 之前已由调用方设置（AXEVIDENCE=1），此处按开关选择预算，
        // 避免把 ax_setEvidenceCapture:YES 设置的证据预算覆盖回常规值。
        BOOL evidenceOn = atomic_load(&sEvidenceCapture);
        atomic_store(&sEntryBudget, evidenceOn ? kAXEntryLogBudgetEvidence : kAXEntryLogBudget);
        atomic_store(&sFieldBudget, evidenceOn ? kAXFieldLogBudgetEvidence : kAXFieldLogBudget);
        atomic_store(&sErrorBudget, kAXErrorLogBudget);
        atomic_store(&sPathLogBudget, kAXPathLogBudget);
        atomic_store(&sFloatLogBudget, kAXFloatLogBudget);
        AXResetSession();
    });

    // centerProvider 仅在 start 阶段读取一次（非 HID 线程）
    if (centerProvider) AXCenterStore(centerProvider());

    // step37: 与 AX 0x100925564 / 0x10092556c 同款：注册 BKS 回调之前先建立并持有
    // IOHID event system client（连调两次）。这一步此前缺失，导致 callback 注册后
    // 底层事件投递连接不被维持，出现注入后零 ENTRY / 时通时断。
    // 强持有返回值，与进程同生命周期；AX 从不在 stop 时释放这两个 client。
    if (sCreateSimpleClient) {
        if (!sHIDSystemClient)  sHIDSystemClient  = sCreateSimpleClient(NULL);
        if (!sHIDSystemClient2) sHIDSystemClient2 = sCreateSimpleClient(NULL);
        AXHIDLog([NSString stringWithFormat:@"IOHID simple clients c1=%p c2=%p",
                  sHIDSystemClient, sHIDSystemClient2]);
    } else {
        AXHIDLog(@"IOHID CreateSimpleClient dlsym FAILED (callback may go silent)");
    }

    // step31: 真机实测 BKSHID 二次注册会把回调打成静默（不是幂等）。
    // 默认只注册一次；AXREREG=1 保留旧行为做对照实验。
    const char *reregEnv = getenv("AXREREG");
    BOOL allowRereg = (reregEnv != NULL && strcmp(reregEnv, "1") == 0);
    if (!sRegisteredOnce || allowRereg) {
        // step38 回滚（2026-11-29 16:38 崩溃实证）：
        // 手动 paciza 签名导致 KERN_PROTECTION_FAILURE / possible pointer authentication failure。
        // 崩溃报告 AXOverlayStudio-2026-11-29-163816.ips：frame0 坏指针 0xffff8001046ba5fc
        // (低32位 0x1046ba5fc = callback 地址，PAC diversifier 0x00ed 错误)，栈 __CFMachPortPerform，
        // 且零 CALLBACK_HITS —— 崩溃发生在进入 callback 前的函数指针认证。
        // 历史实证：05:29 裸指针版本 axapp_052931.log 收到 37 个 CALLBACK_HITS=1 type=11 且未崩溃。
        // BKSHIDEventRegisterEventCallback 内部自行处理签名，调用方传裸函数指针即可。
        sRegister((void *)axhid_callback);
        sRegisteredOnce = YES;
        sRegisterCalled = YES;
        AXHIDLog([NSString stringWithFormat:@"REGISTER callback gen=%llu once=%d rereg=%d",
                  (unsigned long long)newGen, sRegisteredOnce ? 1 : 0, allowRereg ? 1 : 0]);
    } else {
        AXHIDLog([NSString stringWithFormat:@"REGISTER skipped gen=%llu (already registered once)",
                  (unsigned long long)newGen]);
    }

    // step34: 第二条通道（AXIOHID=1）。用于判定 overlay 注入后是否整进程 HID 投递被切断。
    const char *iohidEnv = getenv("AXIOHID");
    if (iohidEnv != NULL && strcmp(iohidEnv, "1") == 0) {
        atomic_store(&sIOHIDOnly, YES);
        [self ax_startIOHIDMonitor];
    }
    [self setRunning:YES];
    AXHIDLog([NSString stringWithFormat:@"START gen=%llu reg=%p point=%p type=%p int=%p sender=%p children=%p float=%p",
              (unsigned long long)newGen, sRegister, sGetPoint, sGetType, sGetInteger, sGetSenderID, sGetChildren, sGetFloat]);
    return YES;
}

- (void)stop {
    static const char *kLifecycleKey = "com.vantahud.hid.lifecycle";
    if (dispatch_get_specific(kLifecycleKey) == NULL) {
        dispatch_sync(sLifecycleQueue, ^{ [self stop]; });
        return;
    }
    uint64_t gen = atomic_load(&sGeneration);
    dispatch_sync(sStateQueue, ^{
        if (sPhase != AXHIDEventKindUnknown) AXFinishTouch(AXCenterLoad(NULL), AXHIDEndReasonStop, gen, sSequence);
        atomic_store(&sActive, NO);
        sManager = nil;
        AXCancelWatchdog();
        AXResetSession();
        atomic_store(&sGeneration, gen + 1);   // 使本会话异步任务失效（P0-06/P1-05）
    });
    [self setRunning:NO];
    // stop 后再次 start 必须重新注册（内核链可能已重置 BKS 回调状态）。
    sRegisterCalled = NO;
    AXHIDLog(@"STOP (logical; BKSHID has no unregister)");
}

@end
