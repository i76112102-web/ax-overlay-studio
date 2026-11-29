#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface AXHIDTouchManager : NSObject

+ (instancetype)sharedManager;

/// 启动 HID 事件监听。
///
/// centerProvider:
/// 仅在启动阶段读取一次，用于初始化悬浮球中心坐标。
/// 后续中心坐标由 ax_updateCenterSnapshot: 更新。
///
/// moveHandler:
/// 在主线程执行，接收悬浮球新的目标中心坐标。
///
/// tapHandler:
/// 在主线程执行，仅正常 UP 且满足点击条件时触发。
///
/// 返回值 YES 表示初始化及注册调用流程完成，
/// 不代表已经收到有效 HID 回调或完成设备字段校准。
- (BOOL)startWithCenterProvider:(CGPoint (^)(void))centerProvider
                    moveHandler:(void (^)(CGPoint point))moveHandler
                     tapHandler:(nullable void (^)(void))tapHandler;

/// 停止当前触摸会话。
/// 底层注册若不支持注销，则只停止逻辑处理。
- (void)stop;

/// 远程 setFrame 成功后更新中心坐标快照。
/// 线程安全；HID 状态处理不直接访问 UIKit。
- (void)ax_updateCenterSnapshot:(CGPoint)center;

/// SpringBoard scoped callback 触点喂入（step39）。
/// 由 CrossAppOverlayController 轮询共享 buffer 后调用：x/y 为全局屏幕点，
/// down=触点按下(从未接触->接触)，up=触点抬起，其余为 move。
/// 命中判定复用球心快照（setFrame 成功后更新），仅命中球附近才进入 DOWN。
- (void)ax_feedRemoteTouchX:(CGFloat)x y:(CGFloat)y down:(BOOL)down up:(BOOL)up;

/// 调试入口：真机确认 a0/a1/a2 中某个候选就是真实 path 后，才允许使用该候选坐标。
/// 默认 NO（证据不足时一律拒绝候选坐标）。开启后仍要求唯一候选有效。
- (void)ax_acceptPathCandidates:(BOOL)accept;

/// 证据采集入口：只探测并记录 a0/a1/a2 候选坐标（PATHCAND 日志），不采信、不改变状态机。
/// 默认 NO。采集阶段开启；证据达标后再调用 ax_acceptPathCandidates:。
- (void)ax_setEvidenceCapture:(BOOL)enabled;

/// 自测入口：合成 DOWN/MOVE/UP 快照直接喂给状态机（绕过外部 HID 注入工具）。
/// 用于全自动验证 handler 覆盖、tap/drag 判定与面板切换链路。
/// 仅在 AXSIM=1 调试场景调用；不改变正常启动行为。
/// includeDrag=YES 时先发一次 tap（触发 tapHandler），再发一次 drag（触发 moveHandler）。
- (void)ax_simulateTouches:(BOOL)includeDrag;

/// 当前监听逻辑是否处于运行状态（原子读取，可从任意线程查询）。
@property (nonatomic, readonly) BOOL running;

/// 只读诊断快照：running / generation / fieldTrust / evidenceCapture / pathGate。
/// 不修改任何状态，供能力门控与结构化日志读取。
- (NSDictionary<NSString *, id> *)ax_diagnosticSnapshot;

@end

NS_ASSUME_NONNULL_END
