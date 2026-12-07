# PPU 内网落地清单（一页版）

> 场景：镜像在**外网侧**构建完成 → 拷贝进**无外网**的 PPU 服务器（Alinux V3 / 4× PPU-ZW610E）→ nerdctl 运行。
> 详细背景见 `docs/PPU-镜像构建与部署.md`。

---

## 1. 需要搬进去的东西

| 物品 | 体积 | 说明 |
|---|---|---|
| **`maya-ppu-1.2.2-zw610e-slim.tar.gz`**（推荐） | **1.3GB** | 瘦身后再压缩的根文件系统，含 `maya-ds4` + 运行所需 SDK 库 |
| `maya-ppu-1.2.2-zw610e-slim.tar.gz.sha256` | 几十字节 | 校验和 |
| `maya-ppu-1.2.2-zw610e-rootfs.tar`（可选，完整版） | 11GB | 未瘦身：带编译器、静态库、MKL、asight、pccl |

**瘦身删掉了什么**（运行期不需要）：`PPU_SDK/bin`（clang/lld/ppu-llc）、`CUDA_SDK/bin`（nvcc）、
`CUDA_SDK/include`、`targets/x86_64-linux/include` 头文件、全部 `*.a`/`*.bc` 静态库、
`asight`（性能分析）、`pccl`/`comm_tools`（单机不用）、Intel MKL、`/root/.cache`、apt 缓存与 man/doc。
根文件系统 10.2GB → **4.14GB**，压缩后 1.3GB。**运行期依赖零缺失**（`ldd` 已核）。
| 模型目录 | **~277GB** | DeepSeek V4.1 · Maya-XS（含 Engram 表）。**不在镜像里**，需单独搬 |

> 模型搬运优先用**移动硬盘直连**或内网文件服务。落盘位置建议 `/data/models/`，**必须是本地 NVMe**（Engram 表是随机读，放网络盘会拖垮吞吐）。

---

## 2. 导入镜像

本镜像是**扁平化根文件系统**（不是 `docker save` 的层格式），因此用 `import` 而不是 `load`。
压缩包可直接导入（nerdctl 自动识别 gzip）：

```bash
sha256sum -c maya-ppu-1.2.2-zw610e-slim.tar.gz.sha256
sudo nerdctl import maya-ppu-1.2.2-zw610e-slim.tar.gz maya-ppu:1.2.2-zw610e
sudo nerdctl images | grep maya-ppu
```

若该 nerdctl 版本不认压缩包，先解压再导入：

```bash
gunzip -kc maya-ppu-1.2.2-zw610e-slim.tar.gz > image.tar
sudo nerdctl import image.tar maya-ppu:1.2.2-zw610e
```

导入的镜像**不带 ENTRYPOINT/ENV**，所以运行时必须显式给入口（`run-maya.sh` 已经内置）：

```bash
--entrypoint /usr/local/bin/maya-entrypoint
```

入口脚本自己会补齐 `PATH` / `LD_LIBRARY_PATH` / `MAYA_UPDATE_CHECK`，不需要额外的 `-e`。

---

## 3. 放模型

```bash
sudo mkdir -p /data/models/deepseek-maya-xs
# 把 Maya-XS 的 GGUF 分片 + Engram 表全部放进去（保持文件名原样）
ls /data/models/deepseek-maya-xs | head
df -h /data        # 确认剩余空间 > 100GB（KV / 缓存）
```

---

## 4. 启动

```bash
sudo nerdctl run -d --name maya --network host --ipc host --shm-size 8g \
  --device /dev/alixpu --device /dev/alixpu_ctl \
  --device /dev/alixpu_ppu0 --device /dev/alixpu_ppu1 \
  --device /dev/alixpu_ppu2 --device /dev/alixpu_ppu3 \
  -e PORT=8080 -e API_KEY=sk-team-xxx \
  -v /data/models:/models -v /data/maya:/data \
  --entrypoint /usr/local/bin/maya-entrypoint \
  maya-ppu:1.2.2-zw610e

sudo nerdctl logs -f maya
```

或直接用 `deploy/ppu/run-maya.sh -d --image maya-ppu:1.2.2-zw610e`。

---

## 5. 验收（按顺序，任一步不过就停）

```bash
# ① 容器内看得到 4 张卡
sudo nerdctl exec maya ppu-smi | head -20

# ② 服务活着
curl -s http://127.0.0.1:8080/v1/models -H "Authorization: Bearer sk-team-xxx"

# ③ 出一个 token（这是真正的端到端验证）
curl -s http://127.0.0.1:8080/v1/chat/completions \
  -H "Authorization: Bearer sk-team-xxx" -H "Content-Type: application/json" \
  -d '{"model":"deepseek","messages":[{"role":"user","content":"写一个快速排序"}],"max_tokens":64}'

# ④ 性能基线，记下来
sudo nerdctl exec maya /opt/maya/build/maya-ds4 --help >/dev/null && echo binary.ok
```

---

## 6. 常见故障对照

| 现象 | 原因 | 处理 |
|---|---|---|
| 启动即退出，日志 `看不到 PPU 设备` | 设备节点没给全 | 4 个 `--device` 缺一不可；或临时 `--privileged` |
| `cudaMalloc` 失败 / `HGGC Version: N/A` | 容器内用户态运行时没起来 | 确认没覆盖 `LD_LIBRARY_PATH`；与镜像的 SDK 版本对齐 |
| 加载模型极慢 / 首 token 几十秒 | Engram 表在机械盘或网络盘 | 挪到本地 NVMe；RAM 富余时把表锁进内存 |
| `set_mempolicy ... Operation not permitted` | 容器 NUMA 限制 | 无害警告，可忽略 |
| OOM / 显存不够 | 用了 Maya-S（本体 179GB，超 192GB） | 换 Maya-XS（本体 ≈116GB），或让部分层溢出到 RAM |

---

## 7. 升级与回滚

镜像按 `<版本>-zw610e` 打标签，互不覆盖：

```bash
sudo nerdctl import maya-ppu-<新版本>-zw610e-rootfs.tar maya-ppu:<新版本>-zw610e
sudo nerdctl rm -f maya
sudo nerdctl run -d --name maya ... maya-ppu:<新版本>-zw610e
# 回滚：把 tag 换回旧版本，模型目录不动
```

模型目录与镜像解耦，**换镜像不需要重搬模型**。
