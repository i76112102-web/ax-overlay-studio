//
//  KPTaskPort.m
//  VantaHUD
//

#import "KPTaskPort.h"

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <string.h>
#import <syslog.h>

#import "darksword.h"
#import "offsets.h"
#import "utils.h"

// iOS SDK 不声明这几个（<mach/mach_vm.h> 在 SDK 里是 #error 桩）。
extern kern_return_t mach_vm_read_overwrite(mach_port_t target_task,
                                            mach_vm_address_t address,
                                            mach_vm_size_t size,
                                            mach_vm_address_t data,
                                            mach_vm_size_t *outsize);
extern kern_return_t mach_vm_write(mach_port_t target_task,
                                   mach_vm_address_t address,
                                   vm_offset_t data,
                                   mach_msg_type_number_t dataCnt);
extern kern_return_t mach_vm_allocate(mach_port_t target_task,
                                      mach_vm_address_t *address,
                                      mach_vm_size_t size,
                                      int flags);

#ifndef VM_FLAGS_ANYWHERE
#define VM_FLAGS_ANYWHERE 0x00000001
#endif

#define KP_IE_BITS_OFFSET   0x8u     // struct ipc_entry: ie_object(0x0) + ie_bits(0x8)
#define KP_TASK_SCAN_LIMIT  0x800u   // struct task 前 2KB 足够覆盖 itk_* 段
#define KP_MAX_XFER         (8u * 1024u * 1024u)

#define KP_FAIL(fmt, ...)                                                     \
    do {                                                                      \
        if (errbuf && errlen) {                                               \
            snprintf(errbuf, errlen, fmt, ##__VA_ARGS__);                     \
        }                                                                     \
        syslog(LOG_NOTICE, "[KPPort] " fmt, ##__VA_ARGS__);                    \
    } while (0)

static inline bool kp_is_kptr(uint64_t v) {
    return v >= 0xFFFF000000000000ULL;
}

uint64_t kp_find_task_self_port(uint64_t task, uint32_t *outFieldOffset) {
    if (!ds_is_ready() || !kp_is_kptr(task)) {
        return 0;
    }
    // 分块读：单次 kread 2KB 容易跨页，块读更稳。
    enum { CHUNK = 0x100 };
    for (uint32_t base = 0; base < KP_TASK_SCAN_LIMIT; base += CHUNK) {
        uint8_t buf[CHUNK];
        memset(buf, 0, sizeof(buf));
        ds_kread(task + base, buf, sizeof(buf));
        for (uint32_t i = 0; i + 8 <= CHUNK; i += 8) {
            uint64_t cand = 0;
            memcpy(&cand, buf + i, sizeof(cand));
            if (!kp_is_kptr(cand) || (cand & 0x7)) {
                continue;
            }
            uint32_t bits = ds_kread32(cand);
            if ((bits & 0x80000000u) == 0) {       // io_active 必须置位
                continue;
            }
            uint64_t kobj = ds_kreadptr(cand + off_ipc_port_ip_kobject);
            if (kobj != task) {
                continue;
            }
            if (outFieldOffset) {
                *outFieldOffset = base + i;
            }
            return cand;
        }
    }
    return 0;
}

bool kp_probe_port_ref_words(uint32_t *offs, int maxCount, int *outCount) {
    if (outCount) {
        *outCount = 0;
    }
    if (!ds_is_ready() || offs == NULL || maxCount <= 0) {
        return false;
    }
    uint64_t ourTask = ds_get_our_task();
    if (!kp_is_kptr(ourTask)) {
        return false;
    }
    uint64_t selfPort = task_get_ipc_port_object(ourTask, mach_task_self());
    if (!kp_is_kptr(selfPort) || (selfPort & 0x7)) {
        return false;
    }

    enum { WORDS = 20 };              // 前 0x50 字节：ipc_object 头 + ip_mscount/ip_srights 段
    uint32_t before[WORDS];
    for (int i = 0; i < WORDS; i++) {
        before[i] = ds_kread32(selfPort + (uint32_t)i * 4);
    }

    mach_port_t tmp = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &tmp) != KERN_SUCCESS) {
        return false;
    }
    if (mach_port_mod_refs(mach_task_self(), tmp, MACH_PORT_RIGHT_RECEIVE, -1) != KERN_SUCCESS) {
        return false;
    }
    // COPY_SEND 会让内核给 ipc_port 记一次新引用（io_references + ip_srights 各 +1），
    // 观察哪几个 32 位字变化，就知道要补哪几个计数。
    if (mach_port_insert_right(mach_task_self(), tmp, mach_task_self(), MACH_MSG_TYPE_COPY_SEND) != KERN_SUCCESS) {
        return false;
    }

    int found = 0;
    for (int i = 0; i < WORDS; i++) {
        uint32_t after = ds_kread32(selfPort + (uint32_t)i * 4);
        if (after == before[i] + 1 && found < maxCount) {
            offs[found++] = (uint32_t)i * 4;
        }
    }

    mach_port_mod_refs(mach_task_self(), tmp, MACH_PORT_RIGHT_SEND, -1);

    if (found == 0) {
        syslog(LOG_NOTICE, "[KPPort] ref word probe inconclusive");
        return false;
    }
    if (outCount) {
        *outCount = found;
    }
    return true;
}

mach_port_t kp_task_port_for_task(uint64_t task, uint64_t *outPort, char *errbuf, size_t errlen) {
    if (errbuf && errlen) {
        errbuf[0] = '\0';
    }
    if (outPort) {
        *outPort = 0;
    }
    if (!ds_is_ready()) {
        KP_FAIL("kernel primitives not ready");
        return MACH_PORT_NULL;
    }
    if (!kp_is_kptr(task)) {
        KP_FAIL("invalid task pointer 0x%llx", task);
        return MACH_PORT_NULL;
    }

    uint32_t fieldOff = 0;
    uint64_t port = kp_find_task_self_port(task, &fieldOff);
    if (!port) {
        KP_FAIL("itk_self not found in task 0x%llx", task);
        return MACH_PORT_NULL;
    }

    uint32_t refOffs[4] = {0};
    int refOffCount = 0;
    if (!kp_probe_port_ref_words(refOffs, 4, &refOffCount)) {
        KP_FAIL("cannot locate ipc_port ref fields, aborting (would risk refcount underflow)");
        return MACH_PORT_NULL;
    }

    mach_port_t name = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &name);
    if (kr != KERN_SUCCESS) {
        KP_FAIL("mach_port_allocate failed 0x%x", kr);
        return MACH_PORT_NULL;
    }
    // 释放 receive 权限 -> 名字变成 dead name，条目还在，但不再指向任何端口对象。
    kr = mach_port_mod_refs(mach_task_self(), name, MACH_PORT_RIGHT_RECEIVE, -1);
    if (kr != KERN_SUCCESS) {
        KP_FAIL("drop receive right failed 0x%x", kr);
        return MACH_PORT_NULL;
    }

    // 走系统调用拿一条「格式完全正确」的 send right（ie_bits 由内核自己写），
    // 随后只把 ie_object 换成目标端口，避免手搓 ie_bits 的权限/世代位。
    kr = mach_port_insert_right(mach_task_self(), name, mach_task_self(), MACH_MSG_TYPE_COPY_SEND);
    if (kr != KERN_SUCCESS) {
        KP_FAIL("insert_right(COPY_SEND) failed 0x%x", kr);
        return MACH_PORT_NULL;
    }

    uint64_t ourTask = ds_get_our_task();
    uint64_t entry = task_get_ipc_port_table_entry(ourTask, name);
    if (!entry) {
        KP_FAIL("cannot locate own ipc_entry for name 0x%x", name);
        mach_port_mod_refs(mach_task_self(), name, MACH_PORT_RIGHT_SEND, -1);
        return MACH_PORT_NULL;
    }
    uint64_t entryObj = ds_kreadptr(entry + off_ipc_entry_ie_object);
    uint64_t selfPortObj = task_get_ipc_port_object(ourTask, mach_task_self());
    if (entryObj != selfPortObj) {
        KP_FAIL("own ipc_entry mismatch (0x%llx vs 0x%llx)", entryObj, selfPortObj);
        mach_port_mod_refs(mach_task_self(), name, MACH_PORT_RIGHT_SEND, -1);
        return MACH_PORT_NULL;
    }

    // 关键一步：条目改指向目标端口，并把这次引用补到目标端口的所有引用计数上
    // （io_references 与 ip_srights 各 +1，退出时 ipc_port_release_send 正好各减一次）。
    ds_kwrite64(entry + off_ipc_entry_ie_object, port);
    for (int i = 0; i < refOffCount; i++) {
        uint32_t v = ds_kread32(port + refOffs[i]);
        ds_kwrite32(port + refOffs[i], v + 1);
    }

    uint64_t check = ds_kreadptr(entry + off_ipc_entry_ie_object);
    if (check != ds_kreadptr(port)) {
        KP_FAIL("entry redirect verify failed (0x%llx vs 0x%llx)", check, port);
        return MACH_PORT_NULL;
    }

    syslog(LOG_NOTICE, "[KPPort] task port ok task=0x%llx port=0x%llx itk_self_off=0x%x ref_words=%d/%u/%u name=0x%x",
           task, port, fieldOff, refOffCount, refOffs[0], refOffCount > 1 ? refOffs[1] : 0, name);
    if (outPort) {
        *outPort = port;
    }
    return name;
}

bool kp_port_read(mach_port_t port, uint64_t address, void *buffer, size_t size, size_t *outRead) {
    if (outRead) {
        *outRead = 0;
    }
    if (port == MACH_PORT_NULL || buffer == NULL || size == 0 || size > KP_MAX_XFER) {
        return false;
    }
    mach_vm_size_t got = 0;
    kern_return_t kr = mach_vm_read_overwrite(port,
                                              (mach_vm_address_t)address,
                                              (mach_vm_size_t)size,
                                              (mach_vm_address_t)(uintptr_t)buffer,
                                              &got);
    if (kr != KERN_SUCCESS) {
        return false;
    }
    if (outRead) {
        *outRead = (size_t)got;
    }
    return got == (mach_vm_size_t)size;
}

bool kp_port_write(mach_port_t port, uint64_t address, const void *buffer, size_t size) {
    if (port == MACH_PORT_NULL || buffer == NULL || size == 0 || size > KP_MAX_XFER) {
        return false;
    }
    kern_return_t kr = mach_vm_write(port,
                                     (mach_vm_address_t)address,
                                     (vm_offset_t)(uintptr_t)buffer,
                                     (mach_msg_type_number_t)size);
    return kr == KERN_SUCCESS;
}

bool kp_port_allocate(mach_port_t port, uint64_t size, uint64_t *outAddress) {
    if (outAddress) {
        *outAddress = 0;
    }
    if (port == MACH_PORT_NULL || size == 0) {
        return false;
    }
    mach_vm_address_t addr = 0;
    kern_return_t kr = mach_vm_allocate(port,
                                        &addr,
                                        (mach_vm_size_t)size,
                                        VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS || addr == 0) {
        return false;
    }
    if (outAddress) {
        *outAddress = (uint64_t)addr;
    }
    return true;
}

uint32_t kp_port_read_macho_magic(mach_port_t port, uint64_t address) {
    uint32_t magic = 0;
    if (!kp_port_read(port, address, &magic, sizeof(magic), NULL)) {
        return 0;
    }
    return magic;
}
