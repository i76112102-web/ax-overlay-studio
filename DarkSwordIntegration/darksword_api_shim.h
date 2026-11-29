#ifndef DARKSWORD_API_SHIM_H
#define DARKSWORD_API_SHIM_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const DarkSwordShimErrorDomain;

typedef NS_ENUM(NSInteger, DarkSwordShimErrorCode) {
    DarkSwordShimErrorBackendNotBound   = 1,
    DarkSwordShimErrorNullOutput        = 2,
    DarkSwordShimErrorKCallUnavailable  = 3,
    DarkSwordShimErrorRemoteUnavailable = 4,
    DarkSwordShimErrorInitInProgress    = 5,
    DarkSwordShimErrorInitFailed        = 6
};

// 内核初始化幂等状态。所有入口（主启动流程 / 调试按钮）共用同一 shim 实例状态机。
typedef NS_ENUM(NSInteger, DarkSwordInitState) {
    DarkSwordInitStateNotStarted = 0,  // 尚未初始化，允许启动
    DarkSwordInitStateRunning,         // 初始化执行中，重复调用不重复执行 ds_run
    DarkSwordInitStateSucceeded,       // 已成功，后续调用直接返回缓存结果
    DarkSwordInitStateFailed           // 失败，按重试策略处理
};

typedef BOOL (^DarkSwordInitBlock)(NSError **error);
typedef BOOL (^DarkSwordKReadBlock)(uint64_t address, uint64_t *value, NSError **error);
typedef BOOL (^DarkSwordKWriteBlock)(uint64_t address, uint64_t value, NSError **error);
typedef BOOL (^DarkSwordKCallBlock)(uint64_t functionAddress,
                                    NSArray<NSNumber *> *arguments,
                                    uint64_t *result,
                                    NSError **error);

FOUNDATION_EXPORT NSError *DSError(NSInteger code, NSString *format, ...) NS_FORMAT_FUNCTION(2,3);

@interface DarkSwordAPIShim : NSObject

+ (instancetype)sharedShim;
- (BOOL)isBackendBound;
- (DarkSwordInitState)currentInitState;
- (void)bindLaraBackend;
- (void)setInitBlock:(DarkSwordInitBlock)block;
- (void)setKreadBlock:(DarkSwordKReadBlock)block;
- (void)setKwriteBlock:(DarkSwordKWriteBlock)block;
- (void)setKcallBlock:(DarkSwordKCallBlock)block;
- (void)initExploitWithCompletion:(void (^_Nullable)(BOOL success, NSError * _Nullable error))completion;
// 显式重置初始化状态（仅在确认内核后端已失效、需要整段重来时调用；正常流程勿用）。
- (void)resetInitState;
- (BOOL)kread64:(uint64_t)address value:(uint64_t *)value error:(NSError **)error;
- (BOOL)kwrite64:(uint64_t)address value:(uint64_t)value error:(NSError **)error;
- (BOOL)kcall:(uint64_t)functionAddress
    arguments:(NSArray<NSNumber *> *)arguments
       result:(uint64_t *)result
        error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END

#endif
