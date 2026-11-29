//
//  KernelPrimitives.h
//  VantaHUD
//
//  内核底座：把 Vendor/lara 的 DarkSword(kfd 式 socket PCB KRW + IOSurface 物理 OOB)
//  收敛成项目内唯一的原生语汇。上层（跨 App 注入 / 全局触摸 / 签名绕行）只依赖本类，
//  不再直接碰 ds_* / utils / sbx。
//
//  能力边界（均为真机实测口径）：
//    kernel R/W + kernel_base + kernel_slide + t1sz_boot   —— DarkSword ds_run()
//    任意进程 task / vm_map 解析                            —— utils proc→task→vm_map
//    任意进程内存读写                                       —— vm_map 共享页（mach_vm 直写，不过 dyld）
//    任务端口（tfp0 / 任意 pid）                            —— KPTaskPort 端口工厂 + mach_vm_*
//    沙盒逃逸                                               —— pe/sbx.m ucred→label→ext_set
//    root（uid/gid 归零）                                   —— ucred.posix_cred 直写
//    AMFI / 代码签名开关                                    —— proc_enforce + cs_enforcement_disable
//    KASLR 开关                                             —— launchd p_flag P_DISABLE_ASLR
//

#ifndef KernelPrimitives_h
#define KernelPrimitives_h

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#include <stdint.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const KPErrorDomain;

typedef NS_ENUM(NSInteger, KPErrorCode) {
    KPErrorNotBooted          = 1,
    KPErrorExploitFailed      = 2,
    KPErrorKernelBaseInvalid  = 3,
    KPErrorProcNotFound       = 4,
    KPErrorRemoteMapFailed    = 5,
    KPErrorSandboxEscape      = 6,
    KPErrorTaskPortFailed     = 7,
    KPErrorAMFIPatchFailed    = 8,
    KPErrorElevateFailed      = 9,
    KPErrorASLRFailed         = 10
};

typedef struct {
    bool     ready;              // ds_is_ready()
    bool     kernelBaseVerified; // kernel_base 处读到 MH_MAGIC_64
    bool     sandboxEscaped;
    bool     aslrEnabled;
    bool     rooted;
    bool     amfiPatched;
    bool     kernelTaskPortReady;
    uint64_t kernelBase;
    uint64_t kernelSlide;
    uint64_t t1szBoot;
    uint64_t ourProc;
    uint64_t ourTask;
    uint64_t ourUcred;
    uint64_t ourLabel;
    uint32_t kernelTaskPortName;
} KPState;

@interface KernelPrimitives : NSObject

+ (instancetype)shared;

/// 当前状态快照（未启动时 ready=NO，其余为 0）。
- (KPState)state;

/// 启动内核底座。内部走 DarkSwordAPIShim 的幂等状态机（init_offsets→offsets_init→ds_run），
/// 成功后立刻做 kernel_base 校验。completion 在主线程回调。
/// 注意：本方法内部会同步等待 ds_run，禁止在主线程直接调用同步版本。
- (void)bootWithCompletion:(void (^_Nullable)(BOOL success, NSError *_Nullable error))completion;

/// 同步版本；在主线程调用会立即返回 KPErrorNotBooted 并附说明。
- (BOOL)bootWithError:(NSError *_Nullable *_Nullable)error;

#pragma mark - 内核读写

- (BOOL)readKernel:(uint64_t)address into:(void *)buffer size:(size_t)size;
- (BOOL)writeKernel:(uint64_t)address from:(const void *)buffer size:(size_t)size;
- (uint64_t)readKernel64:(uint64_t)address;
- (uint32_t)readKernel32:(uint64_t)address;

#pragma mark - 进程 / 任务

- (uint64_t)procForPID:(int)pid;
- (uint64_t)procNamed:(const char *)name;
- (uint64_t)taskForPID:(int)pid;
- (uint64_t)vmMapForPID:(int)pid;
/// 返回 "pid name" 行数组；调用前需已 boot。
- (NSArray<NSString *> *)processSnapshot;

#pragma mark - 任务端口（tfp0 / 任意 pid）

/// 内核任务端口。先试 task_for_pid(0)（内核自己造端口，引用计数天然正确），
/// 失败再用端口工厂伪造。返回 MACH_PORT_NULL 表示失败。端口在本进程生命周期内有效。
- (mach_port_t)kernelTaskPortWithError:(NSError *_Nullable *_Nullable)error;

/// 最近一次内核端口来源："task_for_pid(0)" / "fabricated" / nil。
- (nullable NSString *)kernelTaskPortSource;

/// 为任意进程造 task port（跨 App 注入的入口）。调用方负责在退出前不必回收。
- (mach_port_t)taskPortForPID:(int)pid error:(NSError *_Nullable *_Nullable)error;

/// 端口侧内核读写（第二条独立通路，可与 ds_* 交叉校验）。
- (BOOL)readKernelViaPort:(uint64_t)address into:(void *)buffer size:(size_t)size;
- (BOOL)writeKernelViaPort:(uint64_t)address from:(const void *)buffer size:(size_t)size;

/// 用 tfp0 在内核 vm_map 里分配内存（mach_vm_allocate）。返回的地址可直接 kread/kwrite。
- (BOOL)allocateKernelMemory:(uint64_t)size outAddress:(uint64_t *_Nullable)outAddress;

/// 释放 allocateKernelMemory 分配的内存。
- (BOOL)deallocateKernelMemory:(uint64_t)address size:(uint64_t)size;

#pragma mark - 任意进程内存（vm_map 共享页，mach_vm 直写）

/// 把 target 进程 address 所在页映射进本进程地址空间，返回本地基址（页对齐）。
/// 调用方偏移 = address & 0xFFF。返回 0 表示失败。
- (uint64_t)mapRemotePageForPID:(int)pid
                        address:(uint64_t)address
                           size:(uint64_t *_Nullable)outSize
                          error:(NSError *_Nullable *_Nullable)error;

/// 解除映射（同时释放 memory object 端口）。
- (void)unmapRemotePage:(uint64_t)localAddress;

/// 跨进程直达读写：内部按页映射 + 跨页循环，适合 < 1MB 的结构体/字符串。
- (BOOL)readRemote:(int)pid address:(uint64_t)address into:(void *)buffer size:(size_t)size;
- (BOOL)writeRemote:(int)pid address:(uint64_t)address from:(const void *)buffer size:(size_t)size;

#pragma mark - 沙盒 / root / AMFI

/// ucred → cr_label → sandbox → ext_set 全链改写，自带 /var/mobile 写验证。
- (BOOL)escapeSandboxWithError:(NSError *_Nullable *_Nullable)error;

/// ucred.posix_cred 归零（uid/ruid/svuid + gid 组），用 getuid()/geteuid() 现场验证。
- (BOOL)elevateToRootWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)isRoot;

/// proc_enforce=0 且 cs_enforcement_disable=1（能解析到的都写，逐项 read-back 校验）。
- (BOOL)patchAMFIWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)amfiPatched;

/// 一次性落地：沙盒逃逸 → root → AMFI。tfp0 按需创建。
- (BOOL)applyJailbreakPrimitivesWithError:(NSError *_Nullable *_Nullable)error;

#pragma mark - KASLR

/// 读当前 P_DISABLE_ASLR 状态。
- (BOOL)refreshASLRState;
/// 确定性设置 launchd 的 P_DISABLE_ASLR（disabled=YES 即关掉新进程的 ASLR）。
- (BOOL)setASLRDisabled:(BOOL)disabled error:(NSError *_Nullable *_Nullable)error;
/// 翻转 launchd 的 P_DISABLE_ASLR，返回翻转后的值（YES=ASLR 开启）。
- (BOOL)toggleASLR;

#pragma mark - 自检

/// 全链自检，落盘到 path（每行 [KP] key=value）。completion 在主线程回调。
- (void)runSelfTestToPath:(NSString *)path
               completion:(void (^_Nullable)(BOOL ok, NSString *summary))completion;

@end

NS_ASSUME_NONNULL_END

#endif /* KernelPrimitives_h */
