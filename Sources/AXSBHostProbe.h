#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 只读宿主探针。借鉴 Core-SET 的 SBSAccessibilityWindowHostingController /
// registerWindowWithContextID:atLevel: 宿主注册路线。
// 本类只探测、只记录，不注册窗口、不替换当前 CrossApp 窗口主体。
@interface AXSBHostProbe : NSObject

+ (instancetype)shared;

// 执行一次只读探测，输出 [AXSBPROBE] 结构化日志。
// 返回 YES 表示宿主类与注册选择器均存在（仅证明符号可见，不代表注册可用）。
- (BOOL)probeOnce;

// 最近一次探测结果。未探测时为 NO。
@property (nonatomic, readonly) BOOL hostClassVisible;
@property (nonatomic, readonly) BOOL registerSelectorVisible;
@property (nonatomic, readonly) BOOL frameworkLoaded;

// 探测摘要，供诊断面板/日志读取。
- (NSDictionary<NSString *, id> *)summary;

@end

NS_ASSUME_NONNULL_END
