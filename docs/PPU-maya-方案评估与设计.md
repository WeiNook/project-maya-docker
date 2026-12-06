# Project Maya × 真武 PPU × DeepSeek-V4.1-Flash-1017
## 移植评估与设计方案

> 版本 v0.2（2026-12-06 更新，含现场截图核实） · 基线：`mw00/project-maya` v1.2.2（commit `2d09df1`） · 你的 fork：`WeiNook/project-maya-docker`（停在 v1.1.7，落后 **2176** 个提交）
> 目标：4× 真武 **PPU-ZW610E**（49152 MiB/卡，合计 192GB）单机，为团队提供 OpenAI/Anthropic 兼容的代码助手服务
> 交付形态：**镜像**。构建机产出 `.tar` → 拷进内网 → `nerdctl load` → 容器运行

### v0.2 变更（依据服务器截图核实）

| 原判断（v0.1） | 现场事实 | 影响 |
|---|---|---|
| 610E 型号存疑 | **确认为 `PPU-ZW610E`，4 张，49152 MiB/张，驱动 1.6.3-8ee7e7，PPU-SMI 1.18，300W 上限** | R1 降级：卡是真的，但仍需实测带宽（型号无公开规格） |
| 麒麟可能装不上驱动 | **服务器是 Alibaba Cloud Linux V3**（kernel 5.10.134-010.ali8.x86_64）—— **正好在 KMD 官方适配列表内** | R2 基本消解；**不需要装 Alinux 虚拟机**，也不需要找镜像 |
| 用 docker | **服务器用 nerdctl（containerd）** | 交付物改为 `nerdctl load` 的镜像 tar；`--device` 直通写法见部署文档 |
| 虚拟机需验证 | 你明确：虚拟机只做构建，验证在内网或阿里云 PPU | 麒麟虚机（192.168.121.134）定位为**构建机**：可拉 PPU SDK 镜像，且**编译不需要显卡** |
| 未确认运行时状态 | 截图里 **`HGGC Version: N/A`** | 新增待确认项：用户态运行时是否起来了（容器内若仍 N/A，`cudaMalloc` 会失败） |

> 新增文档：`docs/PPU-镜像构建与部署.md`（构建/导出/导入/运行）、`docs/PPU-编译门控清单.md`（ds4 引擎逐行门控）

---

## 0. 一页结论

| 结论 | 判断 |
|---|---|
| **模型侧风险 → 低** | 上游 v1.2.0 起已有独立引擎 `maya-ds4`，**官方支持 DeepSeek-V4.1-Flash-1017**（748B、384 专家、MLA+CSA2、Engram、DSpark 投机解码全部实现）。**不需要自己写模型引擎**——这是本项目最大的一笔"已省"。 |
| **后端移植风险 → 中偏低** | PPU SDK 走 **CUDA 源码级编译兼容**路线（`ppu-clang`），maya 的 CUDA 路径整体复用。进一步量化后：**只编 `maya-ds4` 时，真正要改的 PTX 站点只有 6 个文件约 20 处**，且多数源码里已为"非 NVIDIA 后端"预留了 fallback 结构。 |
| **硬阻塞风险 → 低** | ① 610E 已确认存在（48GB、驱动 1.6.3）；② 服务器 Alinux V3 在官方 KMD 适配列表内；③ 唯一实质风险变成 **`HGGC Version: N/A`**（运行时未加载）与 **610E 实际带宽未知**。 |
| **性能预期** | 解码（写代码）40–100 tok/s 单流；预填充是短板，首版约 300–900 tok/s，调优目标 ≥1500 tok/s。**必须实测**，不要用本页数字对外承诺。 |
| **工期** | 1 人 ≈ 3–4 周（比 v0.1 缩短：模型引擎已有、驱动环境合规）；2 人并行 ≈ 2–3 周。 |
| **最关键的一步** | 不是写代码，是 **P0 现场核验**：把 `tools/ppu_probe.sh` 在真机上跑一遍。它决定后面所有门控策略、量化档位和工期。 |

---

## 1. 事实基线（已核实）

### 1.1 软件栈

| 事实 | 出处 |
|---|---|
| 编译器 `ppu-clang`，基于 clang/LLVM 13，**兼容 CUDA C/C++ 编程模型**，最高支持 CUDA 12.9（SDK 2.0）/13.0（SDK 2.1） | 阿里云《编译器使用指南》3030344 |
| 可保留 nvcc 编译方式（SDK 提供 CUDA SDK Wrapper / 兼容包） | 同上 1.4 节「与 NVCC 的编译兼容」 |
| **不支持大部分 Texture / Surface 扩展 API 与 inline PTX，编译直接报错**；且不产出 PTX | 阿里云《SDK Release Note》3011255 |
| 计算库：acBLAS/acDNN/acFFT…（语义对应 cuBLAS 等，**非 drop-in**，需头文件 shim 或链接名适配） | 同上 |
| 官方口径：**源码级编译兼容，二进制不兼容** | 同上 |
| 容器：`--device=/dev/alixpu --device=/dev/alixpu_ctl --device=/dev/alixpu_ppu{0..N}`；旧栈需 `UMD_PLATFORM_TYPE=1`、`HGGC_DRIVER_CANDIDATE=UMD`；SDK 2.1 用 `CUDA_VISIBLE_DEVICES` 选卡 | FlagGems/FlagTree 公开部署文档 |
| 管理工具 `ppu-smi`（对标 nvidia-smi），含 Xid、拓扑、MPS、MIG(≤8)、SRIOV、GDR(`alixpu-peermem`) | SDK Release Note |
| 集合通信 PCCL ≈ NCCL 2.27.1 | 同上 |

### 1.2 硬件

| 事实 | 出处 |
|---|---|
| 公开 SKU：810E（96GB HBM2e、700GB/s 片间、PCIe5.0 x16、≤400W）；M890（144GB HBM3、800GB/s、FP32/16/8/4）；V900（216GB、1200GB/s，2027） | 阿里云《Chip Model and Specifications》3175802、官方发布稿 |
| 810E 精度：FP32/BF16/INT8（M890 起才有 FP8/MXFP4） | 同上 |
| **未见 610E / 48GB 型号的任何公开资料** | 多轮检索无果 |

> 关于 610E 的三种可能，需现场 `ppu-smi` 定夺：**(a)** 客户定制/工程样片（E=Engineering），算力与带宽可能低于 810E；**(b)** OEM 白牌型号；**(c)** 810E 的 MIG/切分形态（注意 MIG 最多 8 实例，96/8=12GB，与 48GB 不符，可能性低）。**结论：不要按 810E 的参数做容量与性能假设。**

### 1.3 模型（DeepSeek-V4.1-Flash-1017）

| 属性 | 值 |
|---|---|
| 参数 | 748B（技术报告口径"552B 骨干 + 激活 8B(输入)/16B(输出)"） |
| 结构 | 40 层、hidden 5120、384 路由专家 + 1 共享、top-6、`sqrtsoftplus` 打分、`noaux_tc` |
| 注意力 | MLA（q_lora 1280、o_lora 1024、head_dim 512、64 头、1 KV 头、qk_rope 64）+ CSA2 跨层 KV 复用（`kv_source_layer_ids`）+ DSA 稀疏索引（index_topk 512） |
| 特色件 | Engram n-gram 表（`engram_num_embeddings` 3.84 亿/层）、DSpark 投机解码（3 层 MTP、block 5、markov rank 256）、Vision 塔 |
| 上下下文 | 1M（maya 默认给 256K，内存不够降 64K） |
| 量化（上游官方档） | Maya-XS **277GB**（专家 ~1.6bit）/ Maya-S **340GB**（2–3bit）/ UD-IQ1_M 301GB / EXL3 2.25 362GB |

**关键结构洞察**：`maya-ds4` 不是从零适配——上游第一引擎 `maya`（GLM-5.3-Flash）本身就用 **DeepSeek 系的 MLA + DSA 稀疏索引 + MTP + ngram**，`docs/GLM5-FLASH.md` 明确写了"DeepSeek-style sparse-attention indexer (DSA)"。两个引擎共享同一套数值与 KV 抽象，这正是 DS4 引擎能在 748B 规模上跑起来的原因。

### 1.4 代码现状（移植面量化）

| 指标 | 数值 | 含义 |
|---|---|---|
| `.cu/.cuh` 文件 | 69 个 | 整体复用，不重写 |
| **inline PTX / mma.sync / cp.async / wmma 出现点** | **54 处**，集中在 9 个文件 | **这是移植的主战场，但规模可控** |
| CUDA runtime API 调用 | 数千处（cudaMalloc/Memcpy/Stream/Graph 等） | PPU SDK 兼容，**不改** |
| cuBLAS 使用文件 | 2 个 | 改 acBLAS 或 shim，代价小 |
| 现有后端 | CUDA / HIP / SYCL(Intel) / Metal(Apple) | 有成熟"加法"模板 |
| 你的 fork 相对上游的改动 | **仅 5 个新增 Docker 文件**（288 行，无源码改动） | 同步成本极低 |
| 上游是否已有 Docker | 有（`docker/Dockerfile` + `build.sh` + `docs/DOCKER.md`，编译 `maya`/`maya-ds4`/`maya-mm3` 三引擎） | **你的根目录 Dockerfile 已被上游方案取代** |

> ⚠️ 重要：你的 fork 的 `Dockerfile` 用的是旧命名（`STRATA_ENABLE_CUDA`、`--model Maya-S`、只编 `maya` 一个 target、sm_86/A10）。上游 v1.2.x 已把选项改为 `MAYA_ENABLE_*`、模型名改为 `glm-maya-s`、工程名改为 `maya`。**同步时不要机械 rebase——Docker 层要重做，不是合并。**

---

## 2. 总体方案

### 2.1 分层改造视图

```
┌──────────────────────────────────────────────────────────────┐
│ 团队入口：Claude Code / CodeBuddy / Cline / IDE 插件          │
│    OpenAI /v1/chat/completions · Anthropic /v1/messages       │
└───────────────────────────┬──────────────────────────────────┘
                            │ serve/server.py（上游自带，含工具调用/思考档/并行会话）
┌───────────────────────────▼──────────────────────────────────┐
│ 引擎层（不改）                                                │
│   maya-ds4  ← DeepSeek-V4.1-Flash-1017（目标）                │
│   maya      ← GLM-5.3-Flash（备选/降级）                      │
└───────────────────────────┬──────────────────────────────────┘
                            │  kernel 启动 / 显存 / 流 / 图
┌───────────────────────────▼──────────────────────────────────┐
│ 后端抽象层（改造重点）                                        │
│   MAYA_USE_CUDA │ MAYA_USE_HIP │ MAYA_USE_SYCL │ MAYA_USE_PPU │★新增
│   ├─ cmake/ppu_backend.cmake        （依 hip_backend.cmake 模板）
│   ├─ 能力门控宏 MAYA_NO_PTX         （替代散落的 !MAYA_USE_HIP）
│   └─ include/maya/ppu_compat/       （acBLAS→cublas 头 shim，按需）
└───────────────────────────┬──────────────────────────────────┘
                            │  CUDA 兼容 runtime/driver API
┌───────────────────────────▼──────────────────────────────────┐
│ PPU SDK（T-Head SAIL v2.x）：UMD/HGGC + ppu-clang + acBLAS    │
└───────────────────────────┬──────────────────────────────────┘
                            │  KMD（alixpu）+ /dev/alixpu_ppu0..3
┌───────────────────────────▼──────────────────────────────────┐
│ 4× 真武 610E 48GB  ←  主机 RAM（Engram/冷专家）← NVMe（161GB 表）│
└──────────────────────────────────────────────────────────────┘
```

### 2.2 两条移植路线（并行试，A 先跑通）

**路线 A：CUDA 源码 + ppu-clang（推荐，主力）**
保持 `.cu` 源码不动，新增 `MAYA_ENABLE_PPU`，用 `ppu-clang` 编译 CUDA 源码，链接 PPU 的 cudart/acBLAS。改动集中在构建系统与 PTX 门控。

**路线 A′：借用 SDK 的 nvcc 包装（零改动的探路）**
SDK 声称"可继续保留 nvcc 编译方式"。把 `CMAKE_CUDA_COMPILER` 指向 PPU 提供的 nvcc 包装，先验证 **90% 代码能否原样编译通过**。若能，则 PPU 的 `hgvm` 接受 inline PTX（"扩展 PTX 指令"），工期立刻砍半；若不能，退回 A。

**路线 B：SYCL 式源码改写（不推荐，兜底）**
照 `tools/intel_src_pass.py` 的模式做源码平移 + compat 头。适合局部救某些 kernel，不适合全量——成本是 A 的 3–5 倍。

> 决策依据来自 P0 的能力矩阵：`cp_async` / `mma_sync_int8` / `wmma_f16` 三项编译结果，直接决定走 A 还是 A′，以及 ds4 是否需要永久走非张量核路径。

### 2.3 已完成的第 1 步：同步

已在工作区执行（`D:\Project\maya-ppu\fork`）：

```bash
git fetch --unshallow upstream            # 落后 2176 个提交（v1.1.7 → v1.2.2）
git checkout -b sync/upstream-v1.2.2 upstream/main
git checkout main -- .dockerignore Dockerfile docker-entrypoint.sh \
                      .github/workflows/docker-ghcr.yml tools/docker_build.py
```

结果：**5 个文件全部干净叠加，零冲突**（因为都是新增文件，上游走的是 `docker/` 目录，路径不重叠）。
但这 5 个文件在语义上已过期，处理建议：

| 文件 | 处置 |
|---|---|
| `Dockerfile`（根） | **废弃**，改用 `docker/Dockerfile` + 新增 `--backend ppu` 分支 |
| `docker-entrypoint.sh` | 保留思路，改模型 id 为 `deepseek-maya-xs`、去 `--no-vision` 依需 |
| `.github/workflows/docker-ghcr.yml` | 保留，改为调 `docker/build.sh`，PPU 变体走自托管 runner |
| `tools/docker_build.py` | 保留（它只是 buildx 封装） |
| `.dockerignore` | 保留 |

推回你的 fork：`git push -u origin sync/upstream-v1.2.2`（我这边没有你的凭据，需你执行；或把 master 指过来后开 PR）。

---

## 3. 改造清单（文件级）

### 3.1 新增：`cmake/ppu_backend.cmake`

照 `cmake/hip_backend.cmake` 的结构写，关键差异：

```cmake
# 目标架构：PPU 用 sm_XX 语法还是自有代号，由 P0 探针第 7 节给出
set(MAYA_PPU_ARCH "sm_80" CACHE STRING "PPU target arch")
# 编译器：ppu-clang 以 CUDA 语言模式驱动（-x cu）
set(CMAKE_CUDA_COMPILER "${PPU_SDK}/bin/ppu-clang" CACHE FILEPATH "")
enable_language(CUDA)
# 链接：SDK 的 CUDA 兼容库目录（envsetup.sh 会把它们放进 LD_LIBRARY_PATH）
find_library(PPU_CUDART  NAMES cudart  PATHS ${PPU_SDK}/lib64 REQUIRED)
find_library(PPU_ACBLAS  NAMES acblas  PATHS ${PPU_SDK}/lib64 REQUIRED)
```

`CMakeLists.txt` 处新增：

```cmake
option(MAYA_ENABLE_PPU "Build for T-Head Zhenwu PPU (CUDA-source compatible)" OFF)
# 与 CUDA/HIP/SYCL 互斥（照现有三后端的 FATAL_ERROR 写法）
```

### 3.2 关键技巧：把"散落的 `!MAYA_USE_HIP`"收敛成一个宏

现状：ds4 里所有 CUDA 专属快路径都写成 `#if !defined(MAYA_USE_HIP)`，共 54 处 PTX 点散落在此类条件里。若逐处加 `&& !defined(MAYA_USE_PPU)`，漏一处就是编译失败，且未来每加一个后端都要重来。

**建议**：引入反向宏 `MAYA_NO_PTX`（HIP/SYCL/PPU 都定义它），把条件改写为 `#if !defined(MAYA_NO_PTX)`。一次性收敛，后续新后端零改动。

### 3.3 逐文件改造点

| 文件 | 改什么 | 风险 |
|---|---|---|
| `src/ds4/ds4_gguf.cu` | `cp.async`/`mma.sync int8 m16n8k32` 段（第 540–680 行附近）、`nvcuda::wmma`（1096 起）、`__builtin_amdgcn_wmma_*` → 全部套 `MAYA_NO_PTX`；`q8_tc_dev()` 在 PPU 上必须**编译期**返回 false（不能靠 `cudaDevAttrComputeCapabilityMajor>=8` 运行期判断——PPU 若上报 8.0 会误触发不存在的 kernel） | 中：误触发即链接/运行失败 |
| `src/ds4/ds4_iq.cu` | 顶部 rocwmma 的 macro push/pop、`asm volatile("" : "+v"(...))` 抑制重排 → 门控 | 低 |
| `src/ds4/ds4_pdl.cuh` | PDL（Programmatic Dependent Launch，sm_90 特性）→ PPU 无此机制，退化为普通 `<<<>>>` 启动 | 低（只损性能） |
| `src/ds4/ds4_peer_cuda_compat.cuh` / `ds4_pcie.cuh` / `ds4_peer_vmm.hpp` | peer 访问与 VMM(`cuMemCreate/cuMemMap`) 能力探测；若 PPU 不支持 P2P，强制走 host-staged 路径 | **高**：决定 4 卡是 TP 还是按层/专家分片 |
| `src/core/device.cu` | 增加 `MAYA_USE_PPU` 分支的设备校验（HIP 用 `gcnArchName`，PPU 用 `ppu-smi`/属性查询），并校验 `warpSize` | 中 |
| `maya.py` | `--backend` choices 增加 `"ppu"`（现为 cuda/hip/metal/intel）；`find_nvcc()` 增加 ppu-clang 候选；设备枚举从 `nvidia-smi --query-gpu` 换 `ppu-smi --query`；`LD_LIBRARY_PATH` 走 `envsetup.sh` | 中：maya.py 1.4 万行，但改点集中在 2100–2570 与 14161 |
| `docker/` | 新增 `ppu` 分支：基镜像用 PPU SDK 容器，`--device=/dev/alixpu*`，entrypoint 选 `deepseek-maya-xs` | 低 |

### 3.4 不建议动的部分

- `src/artifact`（GGUF 读取）、`tools/ds4/pack*.py`（量化打包）、`src/ngram`、`serve/`（HTTP 服务）——纯 host 侧，与后端无关，直接复用。
- `third_party/ggml` CPU 路径——它是 PPU 上的**降级/回退基线**，务必保留且先跑通（见 P2）。

---

## 4. 显存与数据摆放（192GB 怎么切）

模型三块数据性质完全不同，必须分开规划：

| 数据 | 体量 | 放哪 | 理由 |
|---|---|---|---|
| **专家权重（热集）** | Maya-XS 主体 ≈ 116GB | **全进 VRAM**（29GB/卡） | 解码是带宽受限，进 VRAM 才能上速度 |
| **Engram n-gram 表** | **161GB**（Q6_K） | **NVMe 流式**（RAM 充裕时锁进 RAM） | 逐 token 随机读行，靠 SSD 容量换显存 |
| **KV cache** | 256K ≈ 4–6GB（q8，CSA2 已压缩） | VRAM | 890B/token 级压缩比，代价小 |
| Vision 塔 / DSpark drafter | 1GB / 8GB | VRAM（按需借用） | 上游已做"用完归还" |

**三档方案对比（4×48GB=192GB）**

| 档位 | 模型总大小 | VRAM 占用 | 余量 | 质量（同下一 token 率） | 结论 |
|---|---|---|---|---|---|
| **Maya-XS**（推荐起步） | 277GB | ≈116GB + KV/工作区 ~20GB = **136GB** | **56GB 富余** | 未公开（XS 档） | ✅ 全 VRAM，延迟最稳 |
| **Maya-S**（质量优先） | 340GB | 179GB + 20GB = **199GB** | **超 7GB** → 约 3–5 层专家溢出到 RAM | **92.6%** | ⚠️ 需 NVMe/RAM 兜底，速度掉 15–30% |
| UD-IQ1_M | 301GB | ≈140GB+20 = 160GB | 32GB | 社区档 | 备选 |

**主机配置建议（比显卡更容易成为瓶颈）**

- **RAM ≥ 512GB**：能把 161GB Engram 表锁进内存，**解码延迟数量级改善**（否则每 token 几次 4K 随机读，延迟 ≈ 0.1–0.3ms×次数）。256GB 是底线，128GB 会很痛苦。
- **本地 NVMe ≥ 2TB**（建议 2 块做软 RAID0 或独立挂载 `/models`）：**绝对不要放网络盘/NAS**。ENGram 是随机 4K 读，网络盘的尾延迟会直接吃掉吞吐。
- PCIe：4 卡需 x16 槽位且**确认协商到 Gen4/Gen5 x16**（`lspci -vv` 看 LnkSta），否则跨卡与 H2D 全废。

---

## 5. 性能预期（带宽模型，待实测替换）

**解码是带宽受限**：每 token 只需读"6/384 的专家 + 共享专家 + 注意力权重"。

```
单 token 权重读取量 ≈ 专家总量 × (6/384) + 共享/注意力
                    ≈ 109GB   × 1.56%    + ≈1GB      ≈ 2.7GB/token
```

若 610E 单卡有效带宽为 B GB/s、4 卡按层切分（同一时刻只有 1 卡在算该层）：

| 单卡带宽 B | 理论上限 | 按 maya 实测效率 25–40% 折 | 单流预期 |
|---|---|---|---|
| 1.2 TB/s | ~440 tok/s | 110–175 | **80–130 tok/s** |
| 1.6 TB/s（≈810E 同级） | ~590 tok/s | 150–235 | **110–180 tok/s** |
| 0.8 TB/s（若 610E 是缩水版） | ~300 tok/s | 75–120 | **50–90 tok/s** |

**参照物**（上游实测，同为"专家在显存"形态）：4×RTX 4090（96GB）跑 GLM-S → **118 tok/s**；2×V100 32GB 跑 Maya-L（有溢出）→ 48 tok/s。

**预填充是真正的短板**：上游 prefill 在 NVIDIA 上靠 `mma.sync` int8 / WMMA 吃满张量核（4×4090 达 4129 tok/s）。PPU 首版若走非张量核回退，**预计只有 300–900 tok/s**（差 5–10 倍）。对"代码助手"场景这是硬伤——agent 一次塞 30K token 上下文，prefill 就要 30–100 秒。
**缓解**：(1) 用 `--parallel` + 提示缓存（`glm_prompt_cache` / DS4 slot keep）让上下文只算一次；(2) 后续用 PPU 的"扩展 PTX/张量核"写专用 prompt kernel；(3) 接受它并把上下文控制在 64K–128K。

> 所有数字必须在 P0 之后用 `./maya.sh --bench` 重测。**本节的用途是给出量级判断和下限预期，不是承诺。**

---

## 6. 里程碑与验收

| 阶段 | 内容 | 产出/验收 | 工期 |
|---|---|---|---|
| **P0 现场核验** | 在真机跑 `tools/ppu_probe.sh`；确认 610E 真实型号/显存/驱动/SDK/Kylin 兼容性；跑通 SDK 自带 `vectorAdd` 与 `cuda-samples` | 能力矩阵表 + `device_props` 输出 + 带宽/IOPS 数字 | 1–2 天 |
| **P1 同步上游** | ✅ 已建 `sync/upstream-v1.2.2`；Docker 层重做为 `docker/` + ppu 分支 | fork 与 v1.2.2 齐平，CI 能出镜像 | 0.5 天 |
| **P2 CPU 基线** | `-DMAYA_ENABLE_CUDA=OFF` 编 CPU 版；跑通 `maya-ds4` + Maya-XS 打包/加载；`ctest` 全绿 | **正确的参考输出**（后续所有 GPU 结果都跟它比） | 2–3 天 |
| **P3 后端骨架** | `MAYA_ENABLE_PPU` + `ppu_backend.cmake` + `MAYA_NO_PTX` 收敛；单卡编译通过、跑通小测试（parity） | `maya-ds4` 单卡能出第一个正确 token | 5–8 天 |
| **P4 四卡 + 正确性** | peer/VMM 探测与降级；4 卡分片；`tests/` 与 `*_parity` 全绿；`--bench` 出数 | 4 卡负载均衡、答案与 CPU 基线一致 | 10–15 天 |
| **P5 服务化** | `serve/server.py` 起服务、API Key、systemd/docker compose、监控、客户端接入 | 团队可用；100 并发内 P95 延迟达标 | 3–5 天 |

**验收硬指标（建议写进项目目标）**
1. `ctest` 通过率 ≥ 基线（不允许"跳过后端相关测试"）。
2. 同一 prompt 在 PPU 与 CPU 基线的 top-1 token 一致率 ≥ 99%（量化误差内）。
3. 单流 decode ≥ 40 tok/s；4 并发聚合 ≥ 100 tok/s；prefill ≥ 300 tok/s。
4. 连续 24h 无 device reset / Xid 报错。

---

## 7. 风险登记

| # | 风险 | 概率 | 影响 | 缓解 |
|---|---|---|---|---|
| R1 | **610E 实际算力/带宽远低于 810E**（或实为定制缩水片） | 中高 | 性能不达预期 | P0 先测带宽；若 <800GB/s，改用更小量化档 + 降上下文目标 |
| R2 | **麒麟 V10（4.19 内核）KMD 加载失败** | 中高 | 全部阻塞 | 先确认驱动包是否含 Kylin 构建；备选：宿主换 Ubuntu 22.04/24.04（容器内仍可跑麒麟工具链）；或要厂商 DKMS 支持 |
| R3 | **PPU 不支持 P2P（`canAccessPeer=0`）** | 中 | 4 卡无法 TP，跨卡走 host，带宽腰斩 | 改用"按层分片 + 专家分片"（maya 本就支持层切分）；只在层内做单卡计算，跨卡仅传激活值 |
| R4 | inline PTX 无法编译且回退路径性能不可接受 | 中 | prefill 慢 5–10× | 先 A′（nvcc 包装）；再按 SDK《tensor core ptx 用户手册》写 PPU 专用 intrinsic kernel |
| R5 | acBLAS 与 cuBLAS 接口不完全一致 | 低 | 编译/链接失败 | 仅 2 个文件用 cuBLAS；写 `ppu_compat/cublas_v2.h` shim（照 `sycl_compat` 先例） |
| R6 | Engram 161GB 随机读成为延迟地板 | 高 | 首 token 慢、并发差 | 本地 NVMe + RAM≥512GB 锁表；开 `Engram prompt read-ahead` |
| R7 | 上游持续演进（2176 提交的漂移） | 高 | 补丁反复冲突 | 我们的改动**全部走"新文件 + 门控宏"**，尽量不碰上游热点文件；每月同步一次 |
| R8 | 许可与合规：模型 MIT、maya 许可需确认商用条款 | 低 | 法务风险 | 上线前确认 `LICENSE` 与 `LICENSE.qwen4` 等分项 |

---

## 8. 需要你确认的 6 件事

1. **真机在哪**：生产服务器（有 4×PPU）的 IP/账号能否给我？没有它，P3 之后无法推进。
2. **610E 的真身**：`ppu-smi -q` 的完整输出（型号、显存、驱动版本、固件、PCIe 链路）。
3. **主机配置**：RAM 容量、NVMe 型号/容量/是否本地盘、CPU 核数（决定 Engram 与冷专家策略）。
4. **操作系统**：生产机也是麒麟 V10 吗？内核版本？能否重装（Ubuntu 24.04 会显著降低 R2 风险）。
5. **使用形态**：并发人数（3 人 vs 30 人差别巨大）、上下文预期（32K/64K/256K）、是否需要看图（Vision 塔 1GB + 320MB 借用）。
6. **网络与镜像源**：内网能否拉 `ghcr.io` / HF 模型（277GB 下载路径）；PPU SDK 与 Docker 镜像是否已在内网落地。

---

## 9. 下一步（我可以立刻做的）

- [x] 同步分支 `sync/upstream-v1.2.2` 已建好（零冲突）
- [x] `tools/ppu_probe.sh` 能力探针（含 warpSize/PTX/P2P/带宽/IOPS 矩阵）
- [ ] 你回传探针报告后：定稿 `ppu_backend.cmake` 与门控清单
- [ ] P2：在麒麟虚拟机上先跑 CPU 基线（这台机器虽无 PPU，但足够验证模型打包、容器、服务链路）
- [ ] 起草 `docker/ppu/Dockerfile` + compose，含设备映射与模型挂载

---

### 附：一句话给决策层

> 模型不用自己造（上游已支持 DeepSeek-V4.1-Flash-1017），真正的工作量是把一个成熟引擎接到国产卡上：**54 处 PTX 要绕过、4 卡互联要摸清、麒麟驱动要落实**。风险不在代码量，在 P0 那两天的现场核验——先测，再承诺。
