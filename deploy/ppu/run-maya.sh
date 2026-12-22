#!/usr/bin/env bash
# 在装有 nerdctl 的 PPU 服务器上启动服务。
#
#   sudo bash deploy/ppu/run-maya.sh                      # 前台（调试用）
#   sudo bash deploy/ppu/run-maya.sh -d                   # 后台
#   sudo bash deploy/ppu/run-maya.sh --image maya-ppu:1.2.2-zw610e
#   sudo bash deploy/ppu/run-maya.sh --models /data/models --data /data/maya
#
# 前置：镜像已 nerdctl load；主机驱动正常（ppu-smi 能看到 4 张 ZW610E）。
set -euo pipefail

IMAGE="maya-ppu:latest"
NAME="maya"
MODELS="/data/models"
DATA="/data/maya"
PORT="8080"
DETACH=""
NUM_PPU=4
API_KEY="${API_KEY:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    -d) DETACH="-d"; shift ;;
    --image) IMAGE="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    --models) MODELS="$2"; shift 2 ;;
    --data) DATA="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --ppu) NUM_PPU="$2"; shift 2 ;;
    *) echo "unknown: $1"; exit 2 ;;
  esac
done

command -v nerdctl >/dev/null || { echo "找不到 nerdctl"; exit 1; }
ppu-smi >/dev/null 2>&1 || { echo "ppu-smi 不可用：驱动没装好，先解决驱动"; exit 1; }

DEV=()
DEV+=(--device /dev/alixpu --device /dev/alixpu_ctl)
for i in $(seq 0 $((NUM_PPU-1))); do DEV+=(--device "/dev/alixpu_ppu$i"); done

mkdir -p "$MODELS" "$DATA"

echo "== 启动 $IMAGE =="
nerdctl rm -f "$NAME" >/dev/null 2>&1 || true

nerdctl run $DETACH \
  --name "$NAME" \
  --entrypoint /usr/local/bin/maya-entrypoint \
  --network host \
  --ipc host \
  --shm-size 8g \
  "${DEV[@]}" \
  -e PORT="$PORT" \
  -e HOST=0.0.0.0 \
  -e API_KEY="$API_KEY" \
  -e MODEL_DIR=/models \
  -e DATA_DIR=/data \
  -v "$MODELS":/models \
  -v "$DATA":/data \
  "$IMAGE"

if [ -n "$DETACH" ]; then
  sleep 3
  nerdctl logs --tail 40 "$NAME" || true
  echo
  echo "服务: http://$(hostname -I | awk '{print $1}'):$PORT"
fi
