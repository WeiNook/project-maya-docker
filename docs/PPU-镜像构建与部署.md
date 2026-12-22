# PPU 镜像：构建、导出、导入、运行

> 适用：Alibaba Cloud Linux V3 / 4× PPU-ZW610E（49152 MiB/卡）/ containerd + nerdctl
> 前置阅读：`docs/PPU-maya-方案评估与设计.md`

---

## 0. 一句话流程

```
构建机（x86_64，有 PPU SDK 镜像，无需显卡）
   └─ tools/build_ppu_image.sh  →  dist/maya-ppu-<ver>-zw610e.tar
                                        │ 拷贝进内网
                                        ▼
内网 PPU 服务器（Alinux V3）
   └─ nerdctl load -i …tar
   └─ deploy/ppu/run-maya.sh -d   →  http://<host>:8080/v1/…
```

**关键前提**：编译不需要显卡，只需要 `ppu-clang` 和目标架构。所以镜像可以在任何能拿到 SDK 镜像的 x86_64 机器上构建。验证（跑模型）必须在有 PPU 的机器上做。

---

## 1. 构建机准备

### 1.0 实测状态（2026-12-06 22:50，在麒麟构建机上实跑）

| 检查项 | 结果 |
|---|---|
| 拉取 SDK 镜像 | ✅ `flagos-base-thead-ppu2.1.0:2.3.0`，Ubuntu 24.04，含 `/usr/local/PPU_SDK/CUDA_SDK` |
| CMake 识别工具链 | ✅ `Found CUDAToolkit 13.0.0` + `Maya: CUDA enabled, arch 80` |
| PTX 构造（mma.sync / cp.async / wmma） | ✅ 全部编译通过（见 `docs/PPU-编译门控清单.md` 顶部实测表） |
| `maya-ds4` 整体编译 | ⚠️ **106 个目标中 105 个通过（0 error）**；`src/ds4/ds4_iq.cu` **编译极慢**（`llc` 单进程 99% CPU、`TIME+` 超过 73 分钟），不是挂死——**需要耐心，或换核数更多的构建机** |
| 编译器真身 | `ppu_clang++`（2.1.0 经 `nvcc` 包装；2.2.1 起直接调 `hgcc`）；架构映射 `sm_80→ppu_10`、`sm_89/sm_90→ppu_15` |
| SDK 版本差异 | **2.2.1 修好了 `__nv_expf` 未实现的问题**（2.1.0 下 `-O0` 的 `expf` kernel 报 `Error : Unimplemnt` + `lld: undefined symbol __nv_expf`，2.2.1 下同一用例 `rc=0` 通过） |
| 空跑 CUDA 程序 | 无卡环境下无法运行（预期） |

**更正记录**：v1 曾把 `ds4_iq.cu` 判为"编译器前端挂死"。实际是**采样错了进程**——`nvcc` 包装在等子进程所以显示 0% CPU，真正在算的是 `llc`（99%）。该文件对 LLVM 极重（3325 行、大量 `#pragma unroll` 与跨量化类型模板实例化），单文件编译可达 1 小时以上。

**结论**：工具链路线成立，**2.2.1 解决了 libdevice 缺口**，剩下的只是"某个 TU 编译慢"。对策：
1. **在 PPU 服务器上构建**（核数远多于这台 8 vCPU 虚拟机），或给构建机更多核；
2. 或对该文件单独降优化（`set_source_files_properties(... COMPILE_FLAGS "-O1")`），用一点性能换编译时间。

### 1.1 基础环境

| 项 | 要求 |
|---|---|
| CPU/内存 | x86_64，≥8 核，≥32GB RAM（编译 `.cu` 每路 2–4GB） |
| 磁盘 | ≥60GB 空闲（SDK 基础镜像 + 构建缓存 + 产物 tar） |
| 镜像仓库 | 能拉到 PPU SDK 基础镜像，或本地已 `docker load` 过一份 |
| 网络 | 首次需拉基础镜像 + PyPI；**离线构建见 §3** |

### 1.1 选择 PPU SDK 基础镜像

镜像里 `builder` 与 `runtime` 都用同一个 SDK 基础镜像，保证编译期/运行期 UMD·HGGC 一致。

| 选项 | 镜像 | 说明 |
|---|---|---|
| **A（默认，已验证可达）** | `harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.1.0:2.3.0` | FlagOS 发布的 PPU 2.1.0 基础镜像，Ubuntu 24.04，含完整 `/usr/local/PPU_SDK` + cmake |
| B | 平头哥官方 SDK 镜像（开发者下载中心「DOCKER 预构建容器镜像」） | 需登录 T-Head 开发者社区 |
| C | 自建：Alinux3 + 手动装 PPU SDK（rpm） | 内网最干净，但要自己维护 |

> 注意：服务器上的驱动是 **1.6.3**、SDK 侧是 **2.1.0**。官方口径「v1.0 之后 KMD 与 SDK 可任意组合」，所以这个搭配成立；若运行期报 HGGC 版本不匹配，就把基础镜像换成与服务器 SDK 版本一致的镜像（B/C）。

### 镜像走 GHCR 中转（runner 连不上 harbor 时）

GitHub runner 在境外，`harbor.baai.ac.cn` 可能很慢或连不上（表现为「拉取 PPU SDK 基础镜像」超时）。
一次中转后一劳永逸：在一台国内机器（例如构建机）把 SDK 镜像推到 GHCR，之后 workflow 的
`sdk_image` 填 GHCR 地址即可（流水线已内置 ghcr 登录步骤）。

```bash
# 国内机器上（能快速拉 harbor）
docker pull harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.2.1:2.3.0
docker tag  harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.2.1:2.3.0 \
           ghcr.io/<owner>/<repo>/sdk:ppu-thead-2.2.1
echo <PAT，需 write:packages> | docker login ghcr.io -u <owner> --password-stdin
docker push ghcr.io/<owner>/<repo>/sdk:ppu-thead-2.2.1
```

然后 Run workflow 时把 `sdk_image` 填 `ghcr.io/<owner>/<repo>/sdk:ppu-thead-2.2.1`。
体积约 16GB，push 一次即可；之后每次构建都从 GHCR 拉（runner 到 GHCR 同属 Azure，最快）。

### 1.2 在服务器上确认 SDK 版本（30 秒）

```bash
cat /usr/local/PPU_SDK/release.yaml        # 或 version.txt
ls /usr/local/PPU_SDK/bin | head           # 看编译器叫什么：ppu-clang？nvcc？
ppu-smi | head -8                          # 确认 HGGC Version 不是 N/A
```

后两项很关键：
- `bin` 里的编译器名字决定 `PPU_CUDA_COMPILER`；
- 你截图里 **HGGC Version: N/A**，说明当时没有加载用户态运行时（或没 `source envsetup.sh`）。容器里如果也这样，`cudaMalloc` 会失败。

---

## 2.0 在 GitHub 上构建（推荐，免维护构建机）

仓库里带了一条 GitHub Actions 流水线：`.github/workflows/ppu-image.yml`

**触发**：仓库页面 → Actions → 「PPU 镜像构建」→ Run workflow；或打 tag `ppu-v*` 自动跑。

**可填参数**：`sdk_image`（默认 2.2.1）、`ppu_arch`（默认 80）、`targets`（默认 `maya-ds4`）、
`push_ghcr`、`export_tar`。

**它会做**：腾磁盘并挪 docker 数据目录到 `/mnt` → 按 `setup.py` 里 pin 的 commit 取 llama.cpp →
从源码编译引擎 → 冒烟测试 → 推 GHCR（`ghcr.io/<owner>/<repo>/maya-ppu:<版本>-zw610e`）→
导出 tar、按 1.9GB 分卷并上传 artifact。

**耗时**：约 40–90 分钟（runner 4 vCPU；`ds4_iq.cu` 单个 TU 就很慢），上限设 350 分钟。

**拿产物**：Actions 运行页底部的 `Artifacts` → `maya-ppu-<版本>-zw610e-tar-parts`（含分卷与 `.sha256`）。
下载后按 Summary 里的三行命令合并、校验、导入内网。

> 私有仓库注意：artifact 有配额，11GB 分卷可能超限；此时把 `export_tar` 关掉，只用 GHCR，
> 或在有外网的机器上 `nerdctl pull` 后再自行 `nerdctl save`。

---


> **2026-12-22 起 CI 产物变化**：工作流导出改为「扁平化根文件系统 → 重建单层镜像（保留 ENTRYPOINT/ENV）→ zstd」，
> 产物名 `maya-ppu-<版本>-zw610e-image.tar.zst`（约 1.3GB，分卷一两个），`nerdctl load -i` 后仍可直接 `nerdctl run`。
> 之前 CI 直接 `docker save` 会带上 SDK 基础镜像的 16GB 层（白化层仍在层里），所以是 4.5GB。

## 2. 构建

```bash
# 最小可用：只编 DeepSeek 引擎（强烈建议首轮这样做，移植面小一半）
./tools/build_ppu_image.sh --targets maya-ds4

# 再带上 GLM 引擎做降级备选
./tools/build_ppu_image.sh --targets "maya-ds4 maya"

# 指定 SDK 镜像 / 架构代号 / 内网 PyPI
./tools/build_ppu_image.sh \
  --sdk-image harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.1.0:2.3.0 \
  --arch sm_80 \
  --pip-index https://<内网>/simple
```

产物：`dist/maya-ppu-1.2.2-zw610e.tar` + `.sha256`。

### 2.1 架构代号 `--arch` 从哪来

`sm_80` 是**占位值**，真实取值必须由探针给出：

```bash
sudo bash tools/ppu_probe.sh --no-bench
# 看第 7 节矩阵里哪个 flag 让 basic_vectorAdd 编译通过：
#   --cuda-gpu-arch=sm_80 / -arch=sm_80 / --offload-arch=... / 无参数
```

### 2.2 构建失败时最常见的三个原因

| 现象 | 原因 | 处理 |
|---|---|---|
| `ppu-clang: error: unknown argument '-gencode'` | CMake 按 NVIDIA 语义传了 `-gencode` | 让 CMake 认成 Clang：`-DCMAKE_CUDA_COMPILER_ID` 由探测决定；必要时 `-DMAYA_PPU_ARCH` 换成 clang 的 `--cuda-gpu-arch` 写法 |
| `asm volatile(...)`: unsupported inline PTX | 张量核/异步拷贝快路径没关 | 确认 `CMakeCache.txt` 里有 `MAYA_NO_PTX=1`；仍有报错则按 `docs/PPU-编译门控清单.md` 逐点加门控 |
| `undefined reference to cublasXxx` | acBLAS 与 cuBLAS 符号名不同 | 见 `docs/PPU-编译门控清单.md` §3（shim） |

---

## 3. 离线（内网）构建

两个外部依赖必须提前落地：

1. **llama.cpp 源码**（ggml 的 CPU 后端）
   ```bash
   git clone --depth 1 --branch <setup.py 里 pin 的 commit> https://github.com/ggml-org/llama.cpp vendor/llama.cpp
   ```
   Dockerfile 检测到 `vendor/llama.cpp/ggml` 就不再联网。
2. **PyPI 依赖** → 用 `--pip-index` 指向内网源；或预先 `pip download` 后改走本地目录。

**推荐做法**：先在有外网的机器上 `docker save` 一份 SDK 基础镜像（`docker save <sdk-image> -o sdk.tar`，约 10–20GB），拷进内网 `docker load`/`nerdctl load`，之后构建完全不依赖外网。

---

## 4. 导入内网并运行

```bash
# 1) 导入镜像
sudo nerdctl load -i maya-ppu-1.2.2-zw610e.tar
sudo nerdctl images | grep maya-ppu

# 2) 模型就位（277GB，走挂载，不进镜像）
sudo mkdir -p /data/models/deepseek-maya-xs
#   把 Maya-XS 的 GGUF 分片 + Engram 表放到上面这个目录
#   建议：本地 NVMe，挂载点 /data；不要放网络盘

# 3) 启动
sudo API_KEY=sk-team-xxx bash deploy/ppu/run-maya.sh -d \
     --image maya-ppu:1.2.2-zw610e \
     --models /data/models --data /data/maya

# 4) 验证
curl -s http://127.0.0.1:8080/v1/models -H "Authorization: Bearer sk-team-xxx"
```

### 4.1 设备直通（nerdctl 的关键一行）

```bash
--device /dev/alixpu         --device /dev/alixpu_ctl
--device /dev/alixpu_ppu0    --device /dev/alixpu_ppu1
--device /dev/alixpu_ppu2    --device /dev/alixpu_ppu3
```

少了 `alixpu_ctl` 或任一 `ppuN`，容器内 `ppu-smi` 会看不到卡（`run-maya.sh` 已按 4 卡生成）。若 nerdctl 的 device cgroup 仍拦，退一步用 `--privileged`：

```bash
sudo nerdctl run --privileged --network host ... ## 仅调试期使用
```

### 4.2 常驻服务（systemd）

```ini
# /etc/systemd/system/maya.service
[Unit]
Description=Maya PPU inference service
After=containerd.service

[Service]
Type=simple
Restart=always
RestartSec=5
ExecStart=/usr/bin/nerdctl run --rm --name maya \
  --network host --ipc host --shm-size 8g \
  --device /dev/alixpu --device /dev/alixpu_ctl \
  --device /dev/alixpu_ppu0 --device /dev/alixpu_ppu1 \
  --device /dev/alixpu_ppu2 --device /dev/alixpu_ppu3 \
  -e PORT=8080 -e API_KEY=sk-team-xxx \
  -v /data/models:/models -v /data/maya:/data \
  maya-ppu:1.2.2-zw610e

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload && sudo systemctl enable --now maya
sudo journalctl -u maya -f
```

### 4.3 客户端接入

服务对外是 OpenAI 与 Anthropic 双兼容接口，编码工具直接指过来：

```bash
# Claude Code / 兼容 Anthropic 的工具
export ANTHROPIC_BASE_URL=http://<ppu-host>:8080
export ANTHROPIC_AUTH_TOKEN=sk-team-xxx
# OpenAI 兼容的工具
export OPENAI_BASE_URL=http://<ppu-host>:8080/v1
export OPENAI_API_KEY=sk-team-xxx
```

---

## 5. 容量与摆放（192GB）

| 数据 | 大小 | 位置 |
|---|---|---|
| 模型本体（Maya-XS，专家 ~1.6bit） | ≈116GB | VRAM（29GB/卡，余量 56GB） |
| Engram n-gram 表 | 161GB | NVMe（RAM ≥512GB 时锁进内存） |
| KV cache（256K，q8，CSA2 压缩） | 4–6GB | VRAM |
| Vision 塔 / DSpark drafter | 1GB / 8GB | VRAM 按需借用 |

若换 Maya-S（340GB，本体 179GB）→ 超出 VRAM 约 7GB，会溢出 3–5 层专家到 RAM，速度降 15–30%。

---

## 6. 验收清单

| 项 | 命令/判据 |
|---|---|
| 卡可见 | 容器内 `ppu-smi` 列出 4× PPU-ZW610E |
| 引擎启动 | 日志出现 4 卡分片、Engram 表加载路径 |
| 输出正确 | 同一 prompt 与 CPU 基线 top-1 token 一致率 ≥99% |
| 单流速度 | `./maya.sh --bench` → decode ≥40 tok/s |
| 并发 | `curl` 4 路并发，P95 延迟可接受 |
| 稳定 | 连续 24h 无 Xid / device reset |

---

## 7. 待确认（会直接影响上述命令）

1. 服务器上 `ls /usr/local/PPU_SDK/bin` 里编译器到底叫什么。
2. `/usr/local/PPU_SDK/release.yaml` 的 SDK 版本号。
3. `ppu-smi` 输出里 **HGGC Version** 是否为 N/A（若一直是 N/A，运行时库没起来）。
4. 主机 RAM 与 NVMe 配置（决定 Engram 放内存还是 SSD）。
