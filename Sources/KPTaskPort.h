//
//  KPTaskPort.h
//  VantaHUD
//
//  任务端口工厂：把「内核读写」升级成「真 task port」。
//
//  做法与 kfd/DarkSword 一系一致，但不碰 struct task 的引用计数、不改任何
//  已有端口的类型，只做两件事：
//
//    1. 在目标 task 的内核结构里定位它自己的 ipc_port（task->itk_self）；
//    2. 在本进程里先正常领一个 send right，再把这条 ipc_entry 的 ie_object
//       重定向到目标端口，并把这一次引用补记到目标端口的引用计数上。
//
//  这样拿到的名字是内核认可的 SEND 权限，mach_vm_* / task_info / thread_* 都能用；
//  进程退出时内核只做一次 ipc_port_release_send，与这里补记的 +1 正好抵消。
//

#ifndef KPTaskPort_h
#define KPTaskPort_h

#include <mach/mach.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 在 task 的内核结构体里扫描它自己的 IPC 端口（命中条件：ip_kobject == task）。
/// 返回 ipc_port 的原始地址（未做任何指针还原，可直接写回 ie_object）；
/// 失败返回 0。outFieldOffset 可为 NULL，非 NULL 时回填 itk_self 在 task 内的偏移。
uint64_t kp_find_task_self_port(uint64_t task, uint32_t *outFieldOffset);

/// 为任意 task 造一个本进程可用的 send right。
/// 成功返回端口名（!= MACH_PORT_NULL），*outPort 回填内核 ipc_port 地址。
/// 失败返回 MACH_PORT_NULL，errbuf 里是原因。
mach_port_t kp_task_port_for_task(uint64_t task, uint64_t *outPort, char *errbuf, size_t errlen);

/// 探测 ipc_port 里与「send right」相关的计数字段偏移（io_references / ip_srights）。
/// 通过给自己 task port 复制一次 send right 后观察哪些 32 位字 +1 得到，全程只读+系统调用。
/// offs 最多写 maxCount 个偏移，*outCount 回填实际个数。
bool kp_probe_port_ref_words(uint32_t *offs, int maxCount, int *outCount);

/// 端口读写（mach_vm_* 薄封装）。size 上限 8MB，越界直接拒绝。
bool kp_port_read(mach_port_t port, uint64_t address, void *buffer, size_t size, size_t *outRead);
bool kp_port_write(mach_port_t port, uint64_t address, const void *buffer, size_t size);

/// 在端口所属的 vm_map 里分配内存（对内核端口即 kernel_map 分配）。
bool kp_port_allocate(mach_port_t port, uint64_t size, uint64_t *outAddress);

/// 用端口读一段内核/对端虚拟地址，校验其 Mach-O 头是否合法。
/// 返回读到的 magic（0 表示读取失败）。
uint32_t kp_port_read_macho_magic(mach_port_t port, uint64_t address);

#ifdef __cplusplus
}
#endif

#endif /* KPTaskPort_h */
