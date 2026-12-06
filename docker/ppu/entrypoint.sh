#!/bin/sh
# 容器入口：先自检 PPU 是否可见，再把参数交给 maya 启动
set -eu

# 扁平化导入（nerdctl import）时镜像不带 ENV，这里自己补齐
export PATH="/opt/maya/.venv/bin:/opt/maya/build:/usr/local/PPU_SDK/ppu-smi/bin:/usr/local/PPU_SDK/asight/bin:/usr/local/PPU_SDK/CUDA_SDK/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LD_LIBRARY_PATH="/usr/local/PPU_SDK/CUDA_SDK/lib64:/usr/local/PPU_SDK/lib"
export MAYA_UPDATE_CHECK=0
export PYTHONUNBUFFERED=1


PORT="${PORT:-8080}"
HOST="${HOST:-0.0.0.0}"
API_KEY="${API_KEY:-}"
MODEL_DIR="${MODEL_DIR:-/models}"
DATA_DIR="${DATA_DIR:-/data}"
CONTEXT="${CONTEXT:-65536}"
PARALLEL="${PARALLEL:-4}"

echo "== PPU 自检 =="
if ! command -v ppu-smi >/dev/null 2>&1; then
  echo "FATAL: 容器内没有 ppu-smi —— 运行镜像的 base 不对" >&2; exit 1
fi
ppu-smi 2>/dev/null | head -20 || true
if ! ppu-smi 2>/dev/null | grep -q "PPU-ZW610E\|PPU-ZW"; then
  cat >&2 <<'MSG'
FATAL: 看不到 PPU 设备。容器必须以设备直通方式启动，缺少任意一个都会失败：
  --device /dev/alixpu --device /dev/alixpu_ctl
  --device /dev/alixpu_ppu0 --device /dev/alixpu_ppu1
  --device /dev/alixpu_ppu2 --device /dev/alixpu_ppu3
MSG
  ls -l /dev | grep -i alixpu || echo "  （容器内 /dev 下没有任何 alixpu 节点）" >&2
  exit 1
fi
echo "== PPU 就绪 =="

mkdir -p "$DATA_DIR" "$MODEL_DIR"

# 允许完全接管命令行：MAYA_CMD='./build/maya-ds4 --pack ...'
if [ -n "${MAYA_CMD:-}" ]; then
  echo "exec: $MAYA_CMD"
  exec sh -c "$MAYA_CMD"
fi

set -- --host "$HOST" --port "$PORT" --models-dir "$MODEL_DIR" --parallel "$PARALLEL"
[ -n "$API_KEY" ] && set -- "$@" --api-key "$API_KEY"
# 首次在容器内做 setup（下载/打包 277GB 模型）时用这个开关；正常启动不要开
if [ "${MAYA_SETUP:-0}" = "1" ]; then
  set -- --setup --download-model --yes "$@" --context "$CONTEXT"
fi

echo "exec: maya.sh $*"
exec ./maya.sh "$@"
