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
