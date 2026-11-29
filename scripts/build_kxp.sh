#!/usr/bin/env bash
#
# build_kxp.sh — compile the self-contained KXP (DarkSword) backend on macOS,
# and package a runnable KXP.ipa harness that exercises the full LPE chain:
#   bootstrap -> kread MH_MAGIC -> proc walk -> forged task port ->
#   sandbox escape -> root -> AMFI -> XPF kernelcache.
#
# Outputs (under build/kxp):
#   kxp                    standalone harness binary (arm64e)
#   libKXP.dylib           kernel-primitive framework for injection into a host
#   HUDSpringBoard.dylib   SpringBoard floating-ball payload (global overlay)
#   KXP.ipa                runnable harness app
#   SHA256SUMS.txt
#
# Mirrors KXP/Makefile exactly (same sources, same include paths, same
# frameworks), but is driven by xcodegen/CI rather than make.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KXP="$ROOT/Vendor/KXP"
OUT="$ROOT/build/kxp"
mkdir -p "$OUT"

if ! command -v xcrun >/dev/null 2>&1; then
  echo "no xcrun: build_kxp.sh needs macOS + Xcode" >&2
  exit 2
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
ARCHS="${KXP_ARCHS:-arm64e}"
MIN_IOS=15.0

OBJC_SOURCES=(
  "$KXP/main.m"
  "$KXP/KXP.m"
  "$KXP/KXPBridge.m"
  "$KXP/sb_inject.m"
  "$KXP/sandbox_escape.m"
  "$KXP/apfs_own.m"
  "$KXP/vendor/kexploit/kexploit_opa334.m"
  "$KXP/vendor/kexploit/krw.m"
  "$KXP/vendor/kexploit/kutils.m"
  "$KXP/vendor/kexploit/offsets.m"
  "$KXP/vendor/kexploit/vnode.m"
  "$KXP/vendor/kpf/patchfinder.m"
)

C_SOURCES=(
  "$KXP"/vendor/utils/*.c
  "$KXP"/vendor/XPF/src/*.c
  "$KXP"/vendor/XPF/external/ChOma/src/*.c
)

INCLUDES=(
  -I"$KXP"
  -I"$KXP/vendor"
  -I"$KXP/vendor/kexploit"
  -I"$KXP/vendor/kpf"
  -I"$KXP/vendor/XPF/src"
  -I"$KXP/vendor/XPF/external/ChOma/include"
  -I"$KXP/vendor/XPF/external/ChOma/src"
)

COMMON_FLAGS=(
  -isysroot "$SDK"
  -arch "$ARCHS"
  -miphoneos-version-min=$MIN_IOS
  -fobjc-arc
  -O2
  -g
  "${INCLUDES[@]}"
  -Wno-unused-function
  -Wno-unused-variable
  -Wno-incompatible-pointer-types
  -Wno-deprecated-declarations
  -Wno-nonportable-include-path
  -Wno-format
  -Wno-unused-const-variable
  -Wno-pointer-sign
)

LINK_FRAMEWORKS=(
  -framework Foundation
  -framework UIKit
  -framework CoreGraphics
  -framework QuartzCore
  -framework IOKit
  -framework CoreFoundation
  -F"$SDK/System/Library/PrivateFrameworks"
  -framework IOSurface
  -lsandbox
  -lz
  -lcompression
)

ALL_SOURCES=("${OBJC_SOURCES[@]}" "${C_SOURCES[@]}")

echo "== compile kxp harness =="
xcrun --sdk iphoneos clang "${COMMON_FLAGS[@]}" "${LINK_FRAMEWORKS[@]}" \
  -o "$OUT/kxp" "${ALL_SOURCES[@]}"

echo "== compile libKXP.dylib =="
xcrun --sdk iphoneos clang "${COMMON_FLAGS[@]}" "${LINK_FRAMEWORKS[@]}" \
  -dynamiclib -install_name @rpath/libKXP.dylib -o "$OUT/libKXP.dylib" \
  "$KXP/KXP.m" "$KXP/sb_inject.m" "$KXP/sandbox_escape.m" "$KXP/apfs_own.m" \
  "$KXP/vendor/kexploit/kexploit_opa334.m" "$KXP/vendor/kexploit/krw.m" \
  "$KXP/vendor/kexploit/kutils.m" "$KXP/vendor/kexploit/offsets.m" \
  "$KXP/vendor/kexploit/vnode.m" "$KXP/vendor/kpf/patchfinder.m" \
  "${C_SOURCES[@]}"

echo "== compile HUDSpringBoard.dylib =="
xcrun --sdk iphoneos clang "${COMMON_FLAGS[@]}" "${LINK_FRAMEWORKS[@]}" \
  -dynamiclib -install_name @rpath/HUDSpringBoard.dylib -o "$OUT/HUDSpringBoard.dylib" \
  "$KXP/hud/HUDSpringBoard.m"

echo "== codesign (ad-hoc) =="
codesign -f -s - "$OUT/kxp" || true
codesign -f -s - "$OUT/libKXP.dylib" || true
codesign -f -s - "$OUT/HUDSpringBoard.dylib" || true

echo "== package KXP.ipa =="
python3 "$ROOT/scripts/make_kxp_ipa.py" "$OUT"

shasum -a 256 "$OUT"/*.ipa "$OUT"/kxp "$OUT"/*.dylib > "$OUT/SHA256SUMS.txt"
ls -lh "$OUT"
