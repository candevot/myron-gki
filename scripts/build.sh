#!/usr/bin/env bash
# 通用 GKI 构建脚本：repo init -> 打补丁 -> Kleaf 编译 -> AnyKernel3 打包
# 环境变量由 .github/workflows/build.yml 注入
set -euo pipefail

: "${FAMILY:?FAMILY 必填}"
PAGE_SIZE="${PAGE_SIZE:-4k}"
ROOT_FLAVOR="${ROOT_FLAVOR:-NoRoot}"
BRAND="${BRAND:-GKI}"

WORK="${WORK:-$PWD/work}"
SRC="$WORK/kernel"
OUT="$WORK/out"
mkdir -p "$OUT"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
flag() { [ "${1:-false}" = "true" ] || [ "${1:-}" = "1" ]; }

# ---------------------------------------------------------------- 内核族映射
case "$FAMILY" in
  5.10-android12) MANIFEST=common-android12-5.10-lts; BRANCH=android12-5.10-lts; KVER=5.10; ANDROID=12 ;;
  5.10-android13) MANIFEST=common-android12-5.10-lts; BRANCH=android13-5.10-lts; KVER=5.10; ANDROID=13 ;;
  5.15-android13) MANIFEST=common-android13-5.15-lts; BRANCH=android13-5.15-lts; KVER=5.15; ANDROID=13 ;;
  5.15-android14) MANIFEST=common-android13-5.15-lts; BRANCH=android14-5.15-lts; KVER=5.15; ANDROID=14 ;;
  6.1-android14)  MANIFEST=common-android14-6.1-lts;  BRANCH=android14-6.1-lts;  KVER=6.1;  ANDROID=14 ;;
  6.6-android15)  MANIFEST=common-android15-6.6-lts;  BRANCH=android15-6.6-lts;  KVER=6.6;  ANDROID=15 ;;
  6.12-android16) MANIFEST=common-android16-6.12-lts; BRANCH=android16-6.12-lts; KVER=6.12; ANDROID=16 ;;
  6.18-android17) MANIFEST=common-android17-6.18-lts; BRANCH=android17-6.18-lts; KVER=6.18; ANDROID=17 ;;
  *) echo "未知内核族: $FAMILY" >&2; exit 1 ;;
esac

if [ "$PAGE_SIZE" = "16k" ]; then
  case "$KVER" in
    6.1|6.6|6.12|6.18) : ;;
    *) echo "16k 页大小不支持 $KVER（仅 6.1+）" >&2; exit 1 ;;
  esac
fi

log "目标: $FAMILY  kernel=$KVER android=$ANDROID page=$PAGE_SIZE root=$ROOT_FLAVOR"

# ---------------------------------------------------------------- 拉源码
if [ ! -d "$SRC/.repo" ]; then
  mkdir -p "$SRC"
  cd "$SRC"
  repo init -u https://android.googlesource.com/kernel/manifest -b "$MANIFEST" --depth=1
  repo sync -c -j"$(nproc)" --no-tags --no-clone-bundle --force-sync --optimized-fetch
else
  cd "$SRC"
  repo sync -c -j"$(nproc)" --no-tags --local-only || true
fi
cd "$SRC"

log "源码就位: $(git -C common log -1 --format='%h %s' | cut -c1-80)"

# ---------------------------------------------------------------- 补丁仓库
clone_pinned() { # clone_pinned <url> <dir> [ref]
  local url="$1" dir="$2" ref="${3:-}"
  [ -d "$dir" ] && return 0
  git clone --depth=1 ${ref:+--branch "$ref"} "$url" "$dir"
}
mkdir -p "$WORK/src"
clone_pinned https://github.com/WildKernels/kernel_patches "$WORK/src/patches" || true

apply_patch() { # apply_patch <file>
  local p="$1"
  [ -f "$p" ] || { log "跳过不存在的补丁: $p"; return 0; }
  log "打补丁: $(basename "$p")"
  patch -p1 -d common --forward < "$p" || {
    echo "补丁失败: $p" >&2
    exit 1
  }
}

# ---------------------------------------------------------------- Root
install_root() {
  local url=""
  case "$ROOT_FLAVOR" in
    BakaSU)        url=https://github.com/Baka-SU/BakaSU ;;
    SukiSU-Nova)   url=https://github.com/SukiSU-Nova/SukiSU-Nova ;;
    KernelSU-Next) url=https://github.com/KernelSU-Next/KernelSU-Next ;;
    KernelSU)      url=https://github.com/tiann/KernelSU ;;
    FinaSU)        url=https://github.com/LyraVoid/FinaSU ;;
    NoRoot)        log "跳过 root"; return 0 ;;
    *) echo "未知 root_flavor: $ROOT_FLAVOR" >&2; exit 1 ;;
  esac
  clone_pinned "$url" "$WORK/src/root"
  log "安装 $ROOT_FLAVOR @ $(git -C "$WORK/src/root" rev-parse --short HEAD)"
  ( cd common && bash "$WORK/src/root/kernel/setup.sh" )
}
install_root

# ---------------------------------------------------------------- SUSFS
if flag "${USE_SUSFS:-false}"; then
  clone_pinned https://gitlab.com/simonpunk/susfs4ksu "$WORK/src/susfs" || \
    clone_pinned https://github.com/simonpunk/susfs4ksu "$WORK/src/susfs"
  SUSFS_PATCH="$(ls "$WORK"/src/susfs/kernel_patches/50_add_susfs_in_gki-android${ANDROID}-${KVER}*.patch 2>/dev/null | head -1)"
  if [ -z "$SUSFS_PATCH" ]; then
    SUSFS_PATCH="$(ls "$WORK"/src/susfs/kernel_patches/*/50_add_susfs_in_*${KVER}*.patch 2>/dev/null | head -1)"
  fi
  [ -n "$SUSFS_PATCH" ] || { echo "找不到 SUSFS 补丁 for android$ANDROID-$KVER" >&2; exit 1; }
  apply_patch "$SUSFS_PATCH"

  # SUSFS 配套的 ksu 侧修复补丁（按上游版本分目录，取最新的）
  FIXDIR="$(ls -d "$WORK"/src/patches/*/susfs_fix_patches/* 2>/dev/null | sort -V | tail -1)"
  if [ -n "${FIXDIR:-}" ]; then
    for p in "$FIXDIR"/*.patch; do [ -f "$p" ] && apply_patch "$p" || true; done
  fi
fi

# ---------------------------------------------------------------- KPM
if flag "${USE_KPM:-false}" && [ "$ROOT_FLAVOR" != "NoRoot" ]; then
  clone_pinned https://github.com/KernelSU-Next/KPatch-Next "$WORK/src/kpatch" || true
  if [ -f "$WORK/src/kpatch/kernel/setup.sh" ]; then
    ( cd common && bash "$WORK/src/kpatch/kernel/setup.sh" ) || log "KPatch setup 失败，KPM 未启用"
  else
    log "KPatch 结构变更，KPM 未启用（需人工确认）"
  fi
fi

# ---------------------------------------------------------------- 网络
if flag "${USE_BBRV3:-false}"; then
  apply_patch "$WORK/src/patches/common/bbrv3/0001-net-tcp-backport-BBRv3-to-android${ANDROID}-${KVER}.patch"
fi

if flag "${BETTER_NET:-false}"; then
  for p in force_tcp_nodelay.patch increase_sk_mem_packets.patch IPv6_NAT_FIX.patch; do
    apply_patch "$WORK/src/patches/common/$p"
  done
fi

# ---------------------------------------------------------------- NTSync
if flag "${USE_NTSYNC:-false}"; then
  apply_patch "$WORK/src/patches/common/ntsync/ntsync_base.patch"
  apply_patch "$WORK/src/patches/common/ntsync/ntsync_compat_android${ANDROID}-${KVER}.patch"
fi

# ---------------------------------------------------------------- ZRAM 压缩
if flag "${USE_LZ4KD:-false}"; then
  # lz4kd / lz4hc 为 zram 后端算法，通过 config fragment 打开；
  # 上游补丁不在 kernel_patches，需按需在此追加 patch 调用。
  cat >> /tmp/frag_zram.config <<'EOF'
CONFIG_ZRAM=y
CONFIG_ZRAM_DEF_COMP_LZ4KD=y
CONFIG_CRYPTO_LZ4HC=y
CONFIG_CRYPTO_ZSTD=y
CONFIG_ZSMALLOC=y
EOF
fi

# ---------------------------------------------------------------- BBG
if flag "${USE_BBG:-false}"; then
  clone_pinned https://github.com/vc-teahouse/Baseband-guard "$WORK/src/bbg" || true
  if [ -f "$WORK/src/bbg/setup.sh" ]; then
    ( cd common && bash "$WORK/src/bbg/setup.sh" ) || log "BBG setup 失败，跳过"
  else
    log "BBG 仓库结构变更，跳过（需人工确认）"
  fi
fi

# ---------------------------------------------------------------- DroidSpaces
if flag "${USE_DROIDSPACES:-false}"; then
  for p in "$WORK"/src/patches/common/droidspaces/*.patch; do
    case "$(basename "$p")" in
      *a16-6.12*) [ "$KVER" = "6.12" ] || continue ;;
      *kabi_1_2_3*|*kabi_3_4_5*|*kabi_6_7_8*) : ;;
    esac
    apply_patch "$p"
  done
fi

# ---------------------------------------------------------------- 可选性能补丁
if flag "${USE_REKERNEL:-false}"; then
  log "Re:Kernel 需外部补丁源（RKPATCH_REPO 未设置），跳过"
fi
if flag "${USE_ADIOS:-false}"; then
  log "Adios 需外部补丁源（ADIOS_PATCH 未设置），跳过"
fi

# ---------------------------------------------------------------- 编译
log "开始编译（Kleaf）"
BUILD_FLAGS=(--config=fast)
if [ "$PAGE_SIZE" = "16k" ]; then
  BUILD_FLAGS+=("--page_size=16k")
fi
if [ -f /tmp/frag_zram.config ]; then
  BUILD_FLAGS+=("--defconfig_fragment=/tmp/frag_zram.config")
fi

tools/bazel build //common:kernel_aarch64_dist "${BUILD_FLAGS[@]}" 2>&1 | tail -40

DIST="$SRC/bazel-bin/common/kernel_aarch64_dist"
[ -d "$DIST" ] || { echo "编译产物缺失: $DIST" >&2; exit 1; }

# ---------------------------------------------------------------- 打包
cp "$DIST"/Image* "$OUT"/ 2>/dev/null || true
cp "$DIST"/System.map "$OUT/System.map-$FAMILY.txt" 2>/dev/null || true

clone_pinned https://github.com/osm0sis/AnyKernel3 "$WORK/src/ak3"
cd "$WORK/src/ak3"
rm -rf .git .github
if [ -f "$DIST/Image.lz4" ]; then cp "$DIST/Image.lz4" ./Image.lz4; else cp "$DIST/Image" ./Image; fi

cat > anykernel.sh <<EOF
kernel.string=$BRAND-$KVER-$FAMILY
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=
supported.versions=
supported.patchlevels=
EOF

ZIPNAME="$OUT/$BRAND-$FAMILY-$PAGE_SIZE-$(date +%Y%m%d).zip"
zip -r9 "$ZIPNAME" . -x ".git/*" >/dev/null
log "完成: $ZIPNAME"
ls -lh "$OUT"
