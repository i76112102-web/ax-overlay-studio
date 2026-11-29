# KXP(DarkSword) 内核底座移植状态 — 2026-11-30

## 已完成（本阶段）

把自包含的 KXP 后端整体移植进本仓库，作为「越狱级内核读写原语」底座：

- `Vendor/KXP/` — opa334 DarkSword 后端源码
  - `vendor/kexploit/`：kexploit_opa334 + krw + kutils + offsets + vnode（ICMP6_FILTER + IOSurface 物理 OOB → PCB 腐蚀 kread/kwrite）
  - `vendor/kpf/patchfinder.m`：`grab_kernelcache()` 定义于此（KXP 自包含，不依赖 lara）
  - `vendor/XPF/src` + `vendor/XPF/external/ChOma`：kernelcache 符号 / kcall gadget
  - `vendor/utils`：file/hexdump/process
  - `KXP.{h,m}`：37 个 C API 门面（bootstrap/kread/kwrite/proc/taskport/remote/sandbox/root/amfi/xpf/kcall）
  - `sb_inject.{h,m}`：伪造 task port → SpringBoard 远程线程注入（全局悬浮球入口）
  - `hud/HUDSpringBoard.m`：SpringBoard 内悬浮球 payload（跨 App 悬浮，区别于 in-app 悬浮）
- `Vendor/KXP/KXPBridge.{h,m}`：ObjC 门面，1:1 映射 KXP C API（供 VantaHUD 上层调用）
- `scripts/build_kxp.sh`：复刻 KXP/Makefile 的 clang 编译链（macOS/CI）
- `scripts/make_kxp_ipa.py`：打包 KXP.app → KXP.ipa
- `.github/workflows/build-kxp.yml`：macos-15 编译 + 上传产物

## 产物目标

`build/kxp/` 下产出：

| 文件 | 说明 |
| --- | --- |
| `kxp` | 独立 harness 二进制（跑完整 LPE 链 + 自检表） |
| `libKXP.dylib` | 内核原语 dylib（可注入宿主 App） |
| `HUDSpringBoard.dylib` | SpringBoard 悬浮球 payload |
| `KXP.ipa` | 可运行成品（unsigned） |
| `SHA256SUMS.txt` | 校验 |

## 静态自检（全绿，本机已跑）

- `tools/kxp_static_test.py` → 19/19
- `tools/proto_check.py` → 0 unresolved
- `tools/offset_sim.py` → 20/20（iPhone16,1 / iOS 18.5 / A17）
- `tools/port_check.py` → 3/3（KXPBridge↔KXP 映射 / 源文件齐全 / 无 lara 泄漏）

## 下一步（阻塞点：本机无 clang/SDK）

1. push 到分支（或 workflow_dispatch）触发 `build-kxp.yml`，macos-15 产出 `build/kxp/KXP.ipa`。
2. 用 zsign 签名装机：
   - 工具 `_re/tools/zsign.exe`；证书 `_re/demo_sign/cert.p12`（密码 `1`）；描述文件 `_re/demo_sign/prov.mobileprovision`
   - bundle id 必须 `app.snowleopard6351.opal6411`；entitlements 用 `Vendor/KXP/entitlements.profile.plist`（profile 实际授予的 6 个 key）
3. 装机后自检证据：App 容器 `Documents/kxp_stage.log` + syslog `[KXP]`。

## 运行时未验证（需真机证据）

- KXP 的 `offsets.m`（iOS 18.5 偏移）只经 `offset_sim.py` 模拟，未真机编译运行。
- `sb_inject.m` 的 ARM64 stub 编码器未真机验证。
- lara 后端已真机验证（`kernel_base=0xfffffff03b610000`、`sandbox=ESCAPED`、`vmmapremotepage match=1`），是同一 DarkSword 家族的对照基线。

## 下一阶段（VantaHUD app 后端切换）

把 VantaHUD 的 lara 后端切到 KXPBridge：需改写 `KernelPrimitives/KPTaskPort/KernelBridge` 与 `CrossAppOverlayController` 的 RemoteCall 路径（lara 与 KXP 的 `off_*` 同名，不能在同一 Mach-O 共存，须整体切换，属大改，需 CI + 真机迭代）。

## 真机运行记录（2026-11-30，设备 iPhone16,1 / iOS 18.1 / 22B83 / A17 Pro）

设备实为 iPhone 15 Pro（A17 Pro / COLL），非 A18 Pro。lara 日志基线 `ispac: yes`、`non-a18 device`。

### 已修复并验证
1. iOS 18 SDK `<mach/mach_vm.h>` 是 `#error` 桩 → KXP.m/sb_inject.m 改局部 `extern` 原型（`mach_vm_read_overwrite/write/allocate/protect`）。
2. `arm_thread_state64_t` 的 `__pc/__sp/__lr` → arm64e SDK 改名 `__opaque_pc/__opaque_sp/__opaque_lr`（sb_inject.m、xpf.c 已适配）。
3. HUDSpringBoard.dylib 缺 `CoreGraphics/QuartzCore` → `build_kxp.sh` LINK_FRAMEWORKS 补上（`_CGPointZero` 未定义符号）。
4. `KXP.m` bootstrap 的 socket 原语校验读错地址：`kread64(g_kernel_base + off_inpcb_inp_socket)` 读的是 Mach-O 头偏移，改为 `kread64(rwSocketPcb/controlSocketPcb + off_inpcb_inp_socket)`。

### 真机运行结论（`--stream` stdout 证据，`early_kread64(0xfffffff02e984000) -> 0x100000cfeedfacf`）
- **利用链本身已在真机跑通**：socket 泄漏 → 内核基址恢复 → MH_MAGIC_64 读回一致（`win??`）。
- bootstrap（含修好的 socket 校验）通过，进入 proc walk 阶段。
- **当前卡点**：`proc_self()`（kutils.m）里 `rwSocketAddr → so_background_thread → thread → tro → proc` 链中某次 `kread64` 读到非法内核地址，触发 `early_kread` 的 `*(int*)1=0` 人为崩溃（`EXC_BAD_ACCESS at 0x1`）。
  - 偏移已与 lara 逐项核对一致：`inp_socket=0x40`、`so_background_thread=0x2b0`、`thread_t_tro=0x3D8`(18.1 A17 Pro)、`tro_proc=0x18`。lara 同链真机拿到 `thread=0xffffffdd37c7e360`/`thread_ro=0xffffffdd35f2d5b8`（raw 指针，非 PAC）。
  - 已加 stderr 诊断日志（`kexploit_opa334.m` 的 `krw_sockets_leak_forever`、`kutils.m` 的 `proc_self`），下次 `--stream` 跑可拿到具体非法地址。

### 产物（本机已就绪）
- `build/kxp/KXP_signed.ipa`（kxp-5，bundle `app.snowleopard6351.opal6411`，zsign 已签，TeamId BN9FBSM8L6）。
- 装机/启动命令：`pymobiledevice3 apps install build/kxp/KXP_signed.ipa` → `pymobiledevice3 developer dvt launch --stream app.snowleopard6351.opal6411`。

### 下一步（阻塞：设备已从 usbmux 断开，需重连/等重启）
1. 确认设备回连（`pymobiledevice3 usbmux list` 出现 `00008130-0014356C228A001C`）。
2. 重装 kxp-5 后 `--stream` 跑，抓 `[KXP] leak:` / `[KXP] proc_self:` 四行，定位是哪一跳读到非法地址。
3. 修偏移或 socket 泄漏差异 → 重跑直到 proc walk 全绿。

---

## 2026-11-30 05:00 后：watchdog 归因 + ipc_port 越界修复（kxp-16 / kxp-17）

### 设备侧证据
- `kxp-2026-11-30-051425.ips`（app crash，pid 623）：
  - `EXC_CRASH / SIGKILL`，`termination.namespace = FRONTBOARD`，`code 0x8BADF00D`
  - reason: `process-launch watchdog transgression ... exhausted real (wall clock) time allowance of 20.00 seconds`
  - 主线程栈：`__semwait_signal → nanosleep → sleep → main`（`--survive` 的 hold 循环）
- 结论：**裸 main() 的 harness 在 iOS 18 上只有 20.00 s 启动窗口**；此前所有“SBX 后 20~30 s panic”都发生在 watchdog SIGKILL 的进程拆除阶段，而不是 SBX 当场。
- `panic-full-2026-11-30-050013.0002.ips`：`zone bound checks: buffer ...+0x78 of length 32 overflows object ... of size 144 in zone [ipc ports]` → 0x20 字节写落在 ipc_port(0x90) 的 +0x78。与 `KXP_IPC_PORT_HDR_COPY = 0x100` 的 `kwritebuf(np_ipc, hdr, 0x100)` 越界写同类（会踩坏相邻 ipc_port，拆除时 zfree 指针不再是对象起点）。

### kxp-16 真机结果（SBX-only + `--survive`）
- bootstrap 成功（`successReadCount: 88`），proc_self、SBX 全绿：`Patched 3 / Changed 2 / Filled 13 / *** SANDBOX ESCAPED (R+W) ***`。
- hold 心跳持续 t=16 s，随后被 watchdog 杀死（20 s 窗口），**设备未 panic**，05:16 仍可 screenshot / pull crash log。
- 结论：SBX 的写集本身不会立即炸内核；拆除 SBX-only 进程也没有触发 zone-bound panic。

### kxp-17 改动（已 CI 绿，产物 kxp-17）
1. `Vendor/KXP/main.m` 改为真正的 UIApplication 宿主：`didFinishLaunching` 立刻返回（解除 watchdog），内核链在后台队列跑；进程常驻，不再靠 main 里 sleep。
2. `KXP_IPC_PORT_HDR_COPY` 0x100 → 0x90（sizeof(struct ipc_port) = 144），消除越界写。

### 待办
- 设备 05:21 从 usbmux 消失（PnP 无 Apple 设备）→ 需开机/解锁后重装 kxp-17。
- 顺序：`--survive` 验证 hold > 60 s（watchdog 解除）→ 全链跑，确认 4~14 阶段是否还触发 ipc_port 拆除 panic。
