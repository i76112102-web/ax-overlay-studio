#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 SpringBoard scoped BKS HID callback 的 arm64e 机器码模板。

callback ABI: void cb(void *a0, void *a1, void *a2, void *event)  ; event in x3
设计：纯线性、无浮点命中判断。callback 只把 (type, x, y, contact) 写入共享 buffer，
命中判定 / DOWN-MOVE-UP 状态机由 App 侧轮询 buffer 完成（复用已验证的 AXHIDTouchManager 状态机）。
所有函数地址与 shmem 地址以立即数占位，App 侧 dlsym 后 patch 真实地址再写入 SpringBoard RWX 页。

共享内存布局（App 分配 mach_vm/mmap，地址 patch 到 LDR x20）：
  +0x00 u64 enable
  +0x08 u64 event_count
  +0x0c u32 type
  +0x10 u64 hit_count
  +0x18 f64 x
  +0x20 f64 y
  +0x48 u64 contact (1=finger present)
函数地址占位（LDR xN,=IMM，patch 时按 16 字节 literal 槽定位）：
  0x1000000000000022  IOHIDEventGetType
  0x1000000000000033  IOHIDEventGetChildren
  0x1000000000000044  CFArrayGetCount
  0x1000000000000055  CFArrayGetValueAtIndex
  0x1000000000000066  IOHIDEventGetFloatValue
shmem 地址占位：0x1000000000000011
"""
from keystone import Ks, KS_ARCH_ARM64, KS_MODE_LITTLE_ENDIAN
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

SHMEM_PLACEHOLDER   = 0x1000000000000011
FN_GETTYPE          = 0x1000000000000022
FN_GETCHILDREN      = 0x1000000000000033
FN_ARRCOUNT         = 0x1000000000000044
FN_ARRGET           = 0x1000000000000055
FN_GETFLOAT         = 0x1000000000000066

TXT = f"""
stp x29, x30, [sp, #-0x40]!
mov x29, sp
str x19, [sp, #0x10]
mov x19, x3
ldr x20, =0x{SHMEM_PLACEHOLDER:016x}
ldr x21, [x20, #0x10]
add x21, x21, #1
str x21, [x20, #0x10]
cbz x19, Lend
mov x0, x19
ldr x16, =0x{FN_GETTYPE:016x}
blr x16
str w0, [x20, #0x0c]
mov x0, x19
ldr x16, =0x{FN_GETCHILDREN:016x}
blr x16
cbz x0, Lend
mov x21, x0
mov x0, x21
ldr x16, =0x{FN_ARRCOUNT:016x}
blr x16
cbz x0, Lend
mov x0, x21
mov x1, #0
ldr x16, =0x{FN_ARRGET:016x}
blr x16
cbz x0, Lend
mov x22, x0
mov x0, x22
mov w1, #0xb0000
ldr x16, =0x{FN_GETFLOAT:016x}
blr x16
str d0, [x20, #0x18]
mov x0, x22
ldr w1, =0xb0001
ldr x16, =0x{FN_GETFLOAT:016x}
blr x16
str d0, [x20, #0x20]
mov x21, #1
str x21, [x20, #0x48]
Lend:
ldp x19, x29, [sp, #0x10]
ldp x29, x30, [sp], #0x40
ret
"""

def main():
    ks = Ks(KS_ARCH_ARM64, KS_MODE_LITTLE_ENDIAN)
    md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
    enc, _ = ks.asm(TXT)
    b = bytes(enc)
    print("SIZE", len(b))
    print("HEX", b.hex())
    for i in md.disasm(b, 0):
        print(f"0x{i.address:04x}  {i.bytes.hex():16s}  {i.mnemonic:8s} {i.op_str}")

if __name__ == "__main__":
    main()

