#!/usr/bin/env bash
# 构建 maya 的 PPU 镜像并导出为可拷贝的 tar。
#
#   ./tools/build_ppu_image.sh                         # 默认参数构建
#   ./tools/build_ppu_image.sh --sdk-image <镜像>      # 指定 PPU SDK 基础镜像
#   ./tools/build_ppu_image.sh --arch sm_90            # 指定 PPU 架构代号（由探针给出）
#   ./tools/build_ppu_image.sh --no-save               # 只构建不导出
#
# 构建机要求：x86_64、能拉取 PPU SDK 基础镜像（或本地已有该镜像）、≥ 60GB 空闲磁盘、
#             能访问 PyPI（或 --pip-index 指向内网源）。**不需要显卡。**
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)

SDK_IMAGE="harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.2.1:2.3.0"
ARCH="sm_80"
TARGETS="maya-ds4 maya"
TAG=""
PIP_INDEX=""
JOBS=""
SAVE=1
# 默认导出到 VMware 共享盘（/mnt/hgfs/D → 主机 D:），避免占用虚拟机磁盘
if [ -d /mnt/hgfs/D ]; then
  OUTDIR="/mnt/hgfs/D/maya-ppu-dist"
else
  OUTDIR="$ROOT/dist"
fi

while [ $# -gt 0 ]; do
  case "$1" in
    --sdk-image) SDK_IMAGE="$2"; shift 2 ;;
    --arch)      ARCH="$2"; shift 2 ;;
    --targets)   TARGETS="$2"; shift 2 ;;
    --tag)       TAG="$2"; shift 2 ;;
    --pip-index) PIP_INDEX="$2"; shift 2 ;;
    --jobs)      JOBS="$2"; shift 2 ;;
    --out)       OUTDIR="$2"; shift 2 ;;
    --no-save)   SAVE=0; shift ;;
    -h|--help)   sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done

VER=$(cat VERSION 2>/dev/null || echo dev)
[ -n "$TAG" ] || TAG="maya-ppu:${VER}-zw610e"

echo "== 构建参数 =="
printf '  SDK 镜像 : %s\n  架构     : %s\n  引擎     : %s\n  镜像标签 : %s\n' "$SDK_IMAGE" "$ARCH" "$TARGETS" "$TAG"

# 离线校验：ggml 源码在不在
if [ ! -d vendor/llama.cpp/ggml ]; then
  echo
  echo "警告：vendor/llama.cpp 不存在。"
  echo "      内网/离线构建必须在仓库里放好 llama.cpp 源码（setup.py 里 pin 的那个 commit）："
  echo "        git clone --depth 1 https://github.com/ggml-org/llama.cpp vendor/llama.cpp"
  echo "      否则 Dockerfile 会尝试联网下载（内网会失败）。"
  echo
fi

DOCKER=${DOCKER:-docker}
command -v "$DOCKER" >/dev/null || { echo "找不到 $DOCKER"; exit 1; }

echo "== docker build =="
"$DOCKER" build \
  -f docker/ppu/Dockerfile \
  -t "$TAG" \
  --build-arg PPU_SDK_IMAGE="$SDK_IMAGE" \
  --build-arg PPU_ARCH="$ARCH" \
  --build-arg MAYA_TARGETS="$TARGETS" \
  ${PIP_INDEX:+--build-arg PIP_INDEX_URL="$PIP_INDEX"} \
  ${JOBS:+--build-arg JOBS="$JOBS"} \
  . 2>&1 | tee "$ROOT/dist-build.log"

"$DOCKER" images "$TAG"

if [ "$SAVE" = "1" ]; then
  mkdir -p "$OUTDIR"
  SAFE=$(echo "$TAG" | tr '/:' '__')
  TAR="$OUTDIR/${SAFE}.tar"
  echo "== 导出镜像 -> $TAR =="
  "$DOCKER" save "$TAG" -o "$TAR"
  sha256sum "$TAR" > "$TAR.sha256"
  ls -lh "$TAR"
  cat "$TAR.sha256"
  cat <<EOF

把它拷到内网服务器后：
  sudo nerdctl load -i $(basename "$TAR")
  sudo bash deploy/ppu/run-maya.sh --image $TAG

（若是 k8s 命名空间的 containerd：nerdctl -n k8s.io load -i ...）
EOF
fi
