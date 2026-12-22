#!/usr/bin/env bash
# 在 PPU 服务器上启动 maya 服务（DeepSeek-V4.1-Flash-1214 Maya-XS，4 卡全用）。
#
#   bash deploy/ppu/start-1214.sh --models /data/models [--api-key sk-xxx] [--port 8080]
#
# 做三件事：
#   1) 预检：模型文件是否在 setup 认识的位置
#   2) bootstrap：在容器内跑一次 maya.sh --setup（生成 pack 索引与配置；离线运行）
#   3) 启动常驻服务容器，把上一步生成的配置挂回去
#
# 说明：
#   - 配置在 maya 里写在 ROOT（/opt/maya/maya-*.json），容器重建会丢，所以 bootstrap 后把它拷出来，
#     下次启动用 -v 挂回同一路径。
#   - 镜像已瘦身（无编译器），setup 若检测到"需要编译"会失败。这里先补构建戳（fake_build_stamp.py），
#     让 setup 直接采用镜像里现成的 maya-ds4。
set -euo pipefail

IMAGE="${IMAGE:-ghcr.io/weinook/project-maya-docker/maya-ppu:1.2.22-zw610e-e716560}"
MODELS="/data/models"
DATA="/data/maya"
PORT="8080"
API_KEY="${API_KEY:-}"
PARALLEL="4"
QUANT="1214-maya-xs"
MODEL_ID="deepseek-1214-maya-xs"
CONFIG_NAME="maya-deepseek-1214-maya-xs.json"
GPU_DEVICES=(/dev/alixpu /dev/alixpu_ctl /dev/alixpu_ppu0 /dev/alixpu_ppu1 /dev/alixpu_ppu2 /dev/alixpu_ppu3)

while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2 ;;
    --models) MODELS="$2"; shift 2 ;;
    --data) DATA="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --api-key) API_KEY="$2"; shift 2 ;;
    --parallel) PARALLEL="$2"; shift 2 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown: $1" >&2; exit 2 ;;
  esac
done

HERE=$(cd "$(dirname "$0")" && pwd)
MODEL_DIR="$MODELS/DeepSeek-V4.1-Flash-1214-Maya-GGUF/Maya-XS"
DSPARK_DIR="$MODELS/DeepSeek-V4.1-Flash-1214-Maya-GGUF/dspark"
CONFIG_OUT="$DATA/$CONFIG_NAME"

die() { echo "ERROR: $*" >&2; exit 1; }
command -v nerdctl >/dev/null || die "找不到 nerdctl"

DEV_ARGS=()
for d in "${GPU_DEVICES[@]}"; do DEV_ARGS+=(--device "$d"); done

echo "== 1) 预检 =="
echo "image : $IMAGE"
nerdctl image inspect "$IMAGE" >/dev/null 2>&1 || die "本机没有这个镜像：$IMAGE（用 nerdctl image ls 看准确 tag）"
[ -d "$MODEL_DIR" ] || die "模型目录不存在：$MODEL_DIR
  5 个 gguf 要放在：$MODEL_DIR/
  例如：mkdir -p '$MODEL_DIR' && mv /你上传的地方/*.gguf '$MODEL_DIR/'"
N=$(find "$MODEL_DIR" -maxdepth 1 -name "*.gguf" | wc -l)
echo "gguf in $MODEL_DIR : $N 个"
[ "$N" -ge 5 ] || die "只找到 $N 个 gguf，Maya-XS 需要 5 个分片"
if [ -f "$DSPARK_DIR/dspark-xs2.bin" ] && [ -f "$DSPARK_DIR/dspark-xs2.json" ]; then
  echo "drafter: 有（$DSPARK_DIR）"
else
  echo "NOTE: 没找到 drafter（$DSPARK_DIR/dspark-xs2.bin，约 4.3GB）。"
  echo "      setup 会问是否下载，默认答案 n（非交互时取默认），于是自动跳过、不联网；"
  echo "      模型照常运行，只是没有投机解码（略慢）。以后想加：把 dspark-xs2.{bin,json} 放进该目录再 --repack。"
fi
mkdir -p "$DATA"

echo
echo "== 2) bootstrap：生成 pack 与配置（离线、用已编好的引擎）=="
nerdctl rm -f maya-boot >/dev/null 2>&1 || true
set +e
nerdctl run --name maya-boot \
  "${DEV_ARGS[@]}" \
  --network none \
  -v "$MODELS":/models \
  -v "$HERE/fake_build_stamp.py":/tmp/stamp.py:ro \
  -e MAYA_CMD="python3 /tmp/stamp.py && ./maya.sh --setup --model $MODEL_ID --models-dir /models --no-vision --yes --no-start" \
  "$IMAGE" 2>&1 | tee /tmp/maya-bootstrap.log
BRC=${PIPESTATUS[0]}
set -e
if [ "$BRC" -ne 0 ]; then
  echo
  echo "bootstrap 失败（rc=$BRC）。完整日志：/tmp/maya-bootstrap.log"
  echo "常见原因："
  echo "  - 模型文件不完整/命名不对 → 见上面 gguf 清单"
  echo "  - 若日志显示在下载/网络处失败 → 确认没传 --download-model（无外网不要传）"
  echo "  - 其它 → 把 /tmp/maya-bootstrap.log 最后 60 行发出来"
  exit "$BRC"
fi

nerdctl cp maya-boot:/opt/maya/"$CONFIG_NAME" "$CONFIG_OUT" \
  || die "bootstrap 结束但没找到配置 /opt/maya/$CONFIG_NAME（看日志里配置文件名）"
nerdctl rm -f maya-boot >/dev/null 2>&1 || true
ls -l "$CONFIG_OUT"
echo "pack: $(ls -d "$MODEL_DIR/maya-ds4" 2>/dev/null || echo '（未生成，检查日志）')"

echo
echo "== 3) 启动服务容器（4 卡）=="
nerdctl rm -f maya >/dev/null 2>&1 || true
RUN_ARGS=(run -d --name maya --restart=always --network host --ipc host --shm-size 8g
  "${DEV_ARGS[@]}"
  -v "$MODELS":/models
  -v "$CONFIG_OUT":/opt/maya/"$CONFIG_NAME":ro
  -e "PORT=$PORT" -e "PARALLEL=$PARALLEL" -e "MODEL_DIR=/models" -e "DATA_DIR=/data")
[ -n "$API_KEY" ] && RUN_ARGS+=(-e "API_KEY=$API_KEY")
nerdctl "${RUN_ARGS[@]}" "$IMAGE"

echo "等待启动（看前 40 行日志）..."
sleep 8
nerdctl logs --tail 40 maya || true

cat <<EOF

== 验证 ==
curl -s http://127.0.0.1:$PORT/v1/models -H "Authorization: Bearer $API_KEY"
curl -s http://127.0.0.1:$PORT/v1/chat/completions \\
  -H "Authorization: Bearer $API_KEY" -H "Content-Type: application/json" \\
  -d '{"model":"deepseek","messages":[{"role":"user","content":"用一句话说明快速排序的原理"}],"max_tokens":128}'
EOF
