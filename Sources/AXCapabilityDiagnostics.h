#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 分层能力位。借鉴 Core-SET 的 feature_mask：
// Kernel READY 不等于悬浮球可交互，中间必须逐级确认。
typedef NS_OPTIONS(NSUInteger, AXCapabilityMask) {
    AXCapabilityNone     = 0,
    AXCapabilityKernel   = 1 << 0,  // kernel R/W 就绪
    AXCapabilityRemote   = 1 << 1,  // RemoteCall 连接 SpringBoard 就绪
    AXCapabilityOverlay  = 1 << 2,  // 跨 App 窗口已安装
    AXCapabilityInput    = 1 << 3,  // HID callback 实际触发
    AXCapabilityHID      = 1 << 4,  // HID 坐标字段可信
    AXCapabilityPathGate = 1 << 5,  // path 候选已通过证据门控
    AXCapabilityHost     = 1 << 6,  // SpringBoard 宿主注册确认
};

@interface AXCapabilityDiagnostics : NSObject

+ (instancetype)shared;

// 置位 / 清位。所有变更线程安全。
- (void)setCapability:(AXCapabilityMask)cap enabled:(BOOL)enabled;
- (BOOL)hasCapability:(AXCapabilityMask)cap;

// 记录会话代数（来自 HID generation），用于对齐日志。
- (void)setGeneration:(uint64_t)gen;

// 记录当前阶段与失败原因，供结构化日志输出。
- (void)setStep:(NSString *)step reason:(nullable NSString *)reason;

// 输出一行 Core-SET 风格结构化日志，前缀 [AXDIAG]。
- (void)emit;

// 输出人类可读快照，供 UI 或调试读取。
- (NSDictionary<NSString *, id> *)snapshot;

@end

NS_ASSUME_NONNULL_END
