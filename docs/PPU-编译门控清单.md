# PPU 编译门控清单（DeepSeek 引擎）

> **2026-12-06 实测更新 —— 本文大部分内容暂时用不上，请先读这一段**
>
> 在 PPU SDK 镜像（`flagos-base-thead-ppu2.1.0:2.3.0` 与 **`2.2.1:2.3.0`**）里实测：SDK 提供了一个完整的
> **CUDA 13.0 兼容工具链** `$PPU_SDK/CUDA_SDK/bin/nvcc`，并且用它编译下列构造**全部通过**：
>
> | 构造 | 结果 |
> |---|---|
> | `vectorAdd` 基础 kernel | ✅ |
> | `mma.sync.aligned.m16n8k32.s8`（内联 PTX） | ✅ |
> | `cp.async.cg / commit_group / wait_group` | ✅ |
> | `nvcuda::wmma`（`<mma.h>`） | ✅ |
> | `-arch=sm_80` / `sm_90` | ✅（该 nvcc 白名单到 `sm_87`） |
>
> 且 CMake 能正常识别：`Found CUDAToolkit: .../CUDA_SDK/... (found version "13.0.0")`、
> `Maya: CUDA enabled, arch 80`。
>
> **结论：走 `-DMAYA_ENABLE_CUDA=ON` + SDK 的 CUDA_SDK 即可，源码一行不用改。**
>
> **更正**：曾把 `ds4_iq.cu` 判为"编译器前端挂死"。实际是**采样错了进程**——`nvcc` 包装等待子进程显示 0% CPU，
> 真正在算的是 `llc`（99%、单个 TU 可跑 1 小时以上）。该文件重（3325 行、大量 `#pragma unroll`、跨量化类型模板实例化），
> **是慢，不是死**。对策：换核数更多的构建机，或对该文件单独降 `-O`。
>
> 下文清单只在两种情况下才需要：① 以后要绕开兼容层、直接用 `ppu-clang`（`MAYA_ENABLE_PPU`）做性能优化；
> ② 兼容层对某个具体构造报错。**优先级：先跑通兼容层路线，性能阶段再考虑本文。**

---

> 范围：**只编 `maya-ds4`**。ik2 / mm3 / hy4 / ling / qwen4moe / metal 全部不参与，移植面因此缩小到一个引擎。
> 结论先行：ds4 引擎里与 PTX 强相关的只有 **6 个文件、约 20 处**，其余早就被 `#if !defined(MAYA_USE_HIP)` 挡在 CUDA 分支外，PPU 直接走"空 kernel / 可移植 kernel"分支即可。

---

## 1. 判定原则

`ppu-clang` 的不支持清单（官方）：**大部分 inline PTX、Texture、Surface**，且不产出 PTX。
所以对每一处 PTX，只有三种处置：

| 处置 | 适用 | 做法 |
|---|---|---|
| **A. 编译期关掉** | 张量核/异步拷贝的加速分支，已有可移植替代 | 用 `MAYA_USE_PPU` 把它排除，落到已有的 fallback |
| **B. 等价替换** | 语义等价的通用构造存在 | 例：`%%globaltimer` → `clock64()`；PDL → 普通启动 |
| **C. 改写** | 只有 PTX 才能表达 | 极少；先不做，等性能阶段再谈 |

ds4 的好消息：几乎所有站点都是 A 或 B。源码里已有 `// elsewhere the kernel is empty and never launched` 这种**为"非 NVIDIA 后端"预留的结构**，PPU 只要加入"elsewhere"这一档。

---

## 2. 站点清单

### 2.1 无需改动（已在 HIP 分支内，PPU 不编译到）

| 文件 | 行 | 内容 |
|---|---|---|
| `src/ds4/ds4_gguf.cu` | 50–54 | `__builtin_amdgcn_ds_swizzle` / `update_dpp` |
| `src/ds4/ds4_iq.cu` | 723–729 | 同上 |
| `src/ds4/ds4_kernels.cu` | 55–58, 1398–1441, 2356–2372 | `wmma_iu8_w32` / `wmma_f32_bf16` / `s_barrier` |
| `src/ds4/ds4_gguf.cu` | 1196–1215 | `set_wmma`（AMD 版） |

> 这些在 `#if defined(MAYA_USE_HIP)` 里，PPU 构建时被预处理器整段丢弃。**只需确认**（编译一次就知道）。

### 2.2 **必须加门控**（CUDA 张量核快路径）

| 文件 | 行 | 内容 | 处置 |
|---|---|---|---|
| `src/ds4/ds4_gguf.cu` | 540–560 | `cp.async.cg/commit_group/wait_group` | A：整段用 `#if !defined(MAYA_NO_PTX)` 包住 |
| `src/ds4/ds4_gguf.cu` | 669–680 | `mma.sync.aligned.m16n8k32.s8` | A：同上 |
| `src/ds4/ds4_gguf.cu` | 1096 | `namespace wm = nvcuda::wmma;` | A：`#if !defined(MAYA_NO_PTX)` |
| `src/ds4/ds4_gguf.cu` | 1237 起 `mx_set_wmma_kernel` | WMMA 门 GEMM | A：kernel 变成空实现；调用点已由 `tc_ok()` 守住 |
| `src/ds4/ds4_kernels.cu` | 1478 | `mma.sync ... s8` | A：同上 |
| `src/ds4/ds4_kernels.cuh` | 258 | 注释（mma BF16 路径说明） | 仅需核对对应实现是否已被门控 |

**关键**：这些 kernel 的调用点由 **运行期** `tc_ok()` / `q8_tc_dev()` 判断（看 `cudaDevAttrComputeCapabilityMajor >= 8`）。PPU 若上报 8.0，就会去启动一个根本没编译进去的 kernel。
⇒ **必须改成编译期**：

```cuda
bool q8_tc_dev() {
#if defined(MAYA_NO_PTX)
    return false;              // PPU / HIP：张量核路径没有编译进来
#else
    ... 原来的 cudaDeviceGetAttribute 判断 ...
#endif
}
```

这是整个移植里**最容易踩、也最难查**的一个坑（表现为 "invalid device function" 或静默错误），务必先改这里。

### 2.3 编译器屏障（`asm volatile("" : "+v"(x))`）

| 文件 | 行 |
|---|---|
| `src/ds4/ds4_iq.cu` | 359, 374, 389, 460, 470, 480, 489, 491, 531 |

作用：阻止编译器把 GEMV 的乘加链重排/合并（保障与参考实现的位级一致）。
`"+v"` 是 GPU 向量寄存器约束，ppu-clang 很可能不支持。

处置：**B**

```cuda
#if defined(MAYA_USE_PPU)
#define DS4_KEEP(x)  asm volatile("" ::: "memory")
#else
#define DS4_KEEP(x)  asm volatile("" : "+v"(x))
#endif
```
⚠️ 这会放松寄存器层面的保序，可能让极少数 case 与 CPU 基线差 last-bit。用 `tests/` 的 parity 用例验证；若真有差异且影响输出，再退化为 `volatile` 局部变量。

### 2.4 PDL（Programmatic Dependent Launch）

| 文件 | 行 | 内容 |
|---|---|---|
| `src/ds4/ds4_pdl.cuh` | 21, 26 | `griddepcontrol.wait` / `launch_dependents` |

PDL 是 sm_90 特性，PPU 无对应机制。处置：**B**

```cuda
#if defined(MAYA_NO_PDL)
static __device__ __forceinline__ void pdl_wait() {}
static __device__ __forceinline__ void pdl_launch_dependents() {}
#endif
```
并在 `pdl_launch()` 里把 `cudaLaunchAttributeProgrammaticStreamSerialization` 之类的属性去掉，退回普通 `<<<>>>`。**只损性能，不影响正确性。**

### 2.5 全局计时器

| 文件 | 行 | 内容 |
|---|---|---|
| `src/ds4/ds4_peer_cuda_compat.cuh` | 60 | `mov.u64 %0, %%globaltimer` |
| `src/ds4/ds4_pcie.cuh` | 46 | 同上 |

处置：**B** → 换 `clock64()`（CUDA 通用内建，时间基准不同但仅用于统计 peer/PCIe 耗时，不影响结果）。

---

## 3. cuBLAS → acBLAS

ds4 引擎对 cuBLAS 的依赖点很少（全局 grep 只有 2 个文件）。两种做法：

1. **首选**：SDK 若自带 `cublas_v2.h` 与同名符号（CUDA SDK Wrapper 的核心能力），什么都不用改。
2. **否则**：写 `include/maya/ppu_compat/cublas_v2.h` 做宏别名（照 `include/maya/sycl_compat/cublas_v2.h` 的先例），把 `cublasSgemm` 等映射到 `acblasSgemm`。

先试 1，失败再写 shim —— 别提前写。

---

## 4. 迭代循环（在服务器上跑）

```bash
# 在服务器上（有 SDK、有卡）
cd /path/to/project-maya
cat > build-ppu.sh <<'EOF'
#!/bin/sh
. /usr/local/PPU_SDK/envsetup.sh || true
cmake -S . -B build-ppu -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DMAYA_ENABLE_PPU=ON \
  -DMAYA_PPU_SDK_ROOT=/usr/local/PPU_SDK \
  -DMAYA_PPU_ARCH=sm_80 \
  -DMAYA_BUILD_TESTS=OFF \
  -DMAYA_PORTABLE=ON \
  -DMAYA_GGML_DIR=/path/to/llama.cpp
cmake --build build-ppu --target maya-ds4 -j 8 2>&1 | tee build-ppu.log
EOF
chmod +x build-ppu.sh && ./build-ppu.sh
```

每轮：**看第一个错误 → 按 §2 定位 → 加门控 → 重编**。预期 5–8 轮收敛。

顺序建议（先易后难，尽早看到进展）：
1. `ds4_pdl.cuh`（2 处，最容易）
2. `ds4_peer_cuda_compat.cuh` / `ds4_pcie.cuh`（globaltimer，2 处）
3. `ds4_iq.cu`（9 处屏障）
4. `ds4_gguf.cu`（cp.async / mma / wmma，主体）
5. `ds4_kernels.cu`（1 处 mma）

---

## 5. 收敛判据

- [ ] `maya-ds4` 链接产出可执行文件
- [ ] 容器内 `ppu-smi` 见 4 卡
- [ ] 加载 Maya-XS 后出第一个 token（不崩、不 OOM）
- [ ] `tests/` 中 ds4 相关 parity 用例与 CPU 基线一致
- [ ] `--bench` 有数（先记录，后优化）
