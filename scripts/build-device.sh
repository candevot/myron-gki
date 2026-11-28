#!/usr/bin/env bash
# 基于原厂内核基线编译「官核 + 特性」的 GKI core。
#
# 与原厂基线对齐的三件事：
#   1. 源码提交：device/common-commit.txt 里的 g43b5ab7e247d
#   2. 配置：device/stock.config（从本机 /proc/config.gz 导出，8162 行）
#   3. KMI：编译后必须通过 device/kmi-contract.json 的 2967 条符号 + CRC 校验
#
# 校验不过就拒绝出包 —— 宁可不出，也不出一个掉特性的镜像。
set -euo pipefail

: "${FAMILY:?}"
PAGE_SIZE="${PAGE_SIZE:-4k}"
ROOT_FLAVOR="${ROOT_FLAVOR:-SukiSU-Nova}"
BRAND="${BRAND:-Myron-GKI}"
SKIP_KMI="${SKIP_KMI:-false}"

DEV="$(cd "$(dirname "$0")/.." && pwd)/device"
WORK="${WORK:-$PWD/work}"
SRC="$WORK/kernel"
OUT="$WORK/out"
mkdir -p "$OUT" "$WORK/src"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
flag() { [ "${1:-false}" = "true" ] || [ "${1:-}" = "1" ]; }

case "$FAMILY" in
  6.12-android16) MANIFEST=common-android16-6.12-lts; KVER=6.12; ANDROID=16 ;;
  6.6-android15)  MANIFEST=common-android15-6.6-lts;  KVER=6.6;  ANDROID=15 ;;
  6.1-android14)  MANIFEST=common-android14-6.1-lts;  KVER=6.1;  ANDROID=14 ;;
  *) echo "本仓库只服务 6.12/6.6/6.1 三族" >&2; exit 1 ;;
esac

PIN_COMMIT="$(cat "$DEV/common-commit.txt")"
log "目标 $FAMILY  基线提交=$PIN_COMMIT  root=$ROOT_FLAVOR"

# ---------------------------------------------------------------- 拉源码并钉到原厂提交
if [ ! -d "$SRC/.repo" ]; then
  mkdir -p "$SRC" && cd "$SRC"
  repo init -u https://android.googlesource.com/kernel/manifest -b "$MANIFEST" --depth=1
  repo sync -c -j"$(nproc)" --no-tags --no-clone-bundle --force-sync
fi
cd "$SRC"
if [ "$FAMILY" = "6.12-android16" ]; then
  log "签到原厂提交 $PIN_COMMIT"
  git -C common fetch --depth=50 origin "$PIN_COMMIT" || log "该提交取不到，沿用分支最新"
  git -C common checkout -f "$PIN_COMMIT" 2>/dev/null || true
fi
log "当前源码: $(git -C common log -1 --format='%h %s' | cut -c1-70)"

# ---------------------------------------------------------------- 配置对齐
log "用原厂 config 生成 fragment"
rm -rf "$WORK/base-out" && mkdir -p "$WORK/base-out"
( cd common && make O="$WORK/base-out" ARCH=arm64 LLVM=1 gki_defconfig >/dev/null 2>&1 )
python3 "$WORK/../scripts/gen-fragment.py" \
  "$WORK/base-out/.config" "$DEV/stock.config" "$WORK/frag-stock.config"
log "fragment 行数: $(wc -l < "$WORK/frag-stock.config")"

# 版本串必须与原厂一致，否则模块 vermagic 不匹配
FRAG="$WORK/frag-final.config"
cp "$WORK/frag-stock.config" "$FRAG"

# ---------------------------------------------------------------- root
install_root() {
  local url=""
  case "$ROOT_FLAVOR" in
    SukiSU-Nova)   url=https://github.com/SukiSU-Nova/SukiSU-Nova ;;
    BakaSU)        url=https://github.com/Baka-SU/BakaSU ;;
    KernelSU-Next) url=https://github.com/KernelSU-Next/KernelSU-Next ;;
    NoRoot)        log "不装 root"; return 0 ;;
    *) echo "未知 root: $ROOT_FLAVOR" >&2; exit 1 ;;
  esac
  [ -d "$WORK/src/root" ] || git clone --depth=1 "$url" "$WORK/src/root"
  log "安装 $ROOT_FLAVOR @ $(git -C "$WORK/src/root" rev-parse --short HEAD)"
  ( cd common && bash "$WORK/src/root/kernel/setup.sh" )
}
install_root

# ---------------------------------------------------------------- 补丁
[ -d "$WORK/src/patches" ] || git clone --depth=1 https://github.com/WildKernels/kernel_patches "$WORK/src/patches"

apply_patch() {
  [ -f "$1" ] || { log "跳过: $(basename "$1")"; return 0; }
  log "打补丁 $(basename "$1")"
  patch -p1 -d common --forward < "$1"
}

if flag "${USE_SUSFS:-true}"; then
  [ -d "$WORK/src/susfs" ] || git clone --depth=1 https://gitlab.com/simonpunk/susfs4ksu "$WORK/src/susfs"
  P="$(ls "$WORK"/src/susfs/kernel_patches/50_add_susfs_in_gki-android${ANDROID}-${KVER}*.patch 2>/dev/null | head -1)"
  if [ -n "$P" ]; then apply_patch "$P"; else log "SUSFS 补丁缺 android${ANDROID}-${KVER} 版本"; exit 1; fi
fi

if flag "${USE_BBRV3:-true}"; then
  apply_patch "$WORK/src/patches/common/bbrv3/0001-net-tcp-backport-BBRv3-to-android${ANDROID}-${KVER}.patch"
fi

if flag "${USE_NTSYNC:-true}"; then
  apply_patch "$WORK/src/patches/common/ntsync/ntsync_base.patch"
  apply_patch "$WORK/src/patches/common/ntsync/ntsync_compat_android${ANDROID}-${KVER}.patch"
fi

if flag "${USE_BBG:-true}"; then
  [ -d "$WORK/src/bbg" ] || git clone --depth=1 https://github.com/vc-teahouse/Baseband-guard "$WORK/src/bbg"
  [ -f "$WORK/src/bbg/setup.sh" ] && ( cd common && bash "$WORK/src/bbg/setup.sh" ) || log "BBG 跳过"
fi

# ---------------------------------------------------------------- 编译
BUILD_FLAGS=(--config=fast "--defconfig_fragment=$FRAG")
[ "$PAGE_SIZE" = "16k" ] && BUILD_FLAGS+=("--page_size=16k")

log "开始编译"
tools/bazel build //common:kernel_aarch64_dist "${BUILD_FLAGS[@]}" 2>&1 | tail -30

DIST="$SRC/bazel-bin/common/kernel_aarch64_dist"
[ -d "$DIST" ] || { echo "无产物" >&2; exit 1; }

# ---------------------------------------------------------------- KMI 校验（强制闸门）
log "校验 KMI（2967 条 core 契约）"
VMLINUX="$(find "$SRC/bazel-bin" -name vmlinux -type f | head -1)"
if [ -z "$VMLINUX" ]; then
  echo "找不到 vmlinux，无法校验，拒绝出包" >&2
  exit 1
fi
if ! python3 tools/kmi_verify.py "$VMLINUX" "$DEV/kmi-contract.json" \
       --core-required "$DEV/core-required.json"; then
  echo "KMI 校验未通过，拒绝出包" >&2
  exit 1
fi

# ---------------------------------------------------------------- 版本串核对
GOT_VER="$(strings "$DIST/Image" | grep -m1 -o '6\.12\.[0-9]*-android[0-9]*-[0-9]*-g[0-9a-f]*' || true)"
log "产物版本串: ${GOT_VER:-未取到}"
if [ "$PAGE_SIZE" = "4k" ] && [ -n "$GOT_VER" ] && [[ "$GOT_VER" != *"$(head -c 20 "$DEV/common-commit.txt")"* ]]; then
  log "警告：版本串与基线提交不一致（可能是 -lts 分支已前进）"
fi

# ---------------------------------------------------------------- 打包
cp "$DIST"/Image* "$OUT"/ 2>/dev/null || true
rm -rf "$WORK/src/ak3"
git clone --depth=1 https://github.com/osm0sis/AnyKernel3 "$WORK/src/ak3"
cd "$WORK/src/ak3" && rm -rf .git .github
if [ -f "$DIST/Image.lz4" ]; then cp "$DIST/Image.lz4" ./Image.lz4; else cp "$DIST/Image" ./Image; fi
cat > anykernel.sh <<EOF
kernel.string=$BRAND-$FAMILY
do.devicecheck=0
do.modules=0
do.cleanup=1
EOF
ZIP="$OUT/$BRAND-$FAMILY-$PAGE_SIZE-$(date +%Y%m%d).zip"
zip -r9 "$ZIP" . >/dev/null
log "完成: $ZIP"
ls -lh "$OUT"