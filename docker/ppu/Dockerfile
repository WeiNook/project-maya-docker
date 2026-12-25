# syntax=docker/dockerfile:1.7
#
# Project Maya —— 真武 PPU (PPU-ZW610E) 镜像
#
# 实测结论（2026-12-06，在 PPU SDK 2.1.0 镜像内验证）：
#   PPU SDK 自带一个完整的 CUDA 13.0 兼容工具链：$PPU_SDK/CUDA_SDK/{bin/nvcc, lib64/libcudart.so.13,
#   lib64/libcublas.so.13, include/cublas_v2.h, include/mma.h}，并且接受 mma.sync / cp.async / nvcuda::wmma。
#   ⇒ 因此【不需要新后端】：仍用 -DMAYA_ENABLE_CUDA=ON，只是把工具链换成 SDK 的 CUDA_SDK。
#     （cmake/ppu_backend.cmake 的 MAYA_ENABLE_PPU 是另一条路：直接用 ppu-clang，留作后续性能优化用）
#
# 注意：SDK 的 nvcc 只认 sm_35..sm_87，**maya 默认架构 120 会失败，必须显式 -DMAYA 枚举到 80**。
#
# 构建不需要显卡；运行需要 4 张 610E 直通进容器。

ARG PPU_SDK_IMAGE=harbor.baai.ac.cn/flagos-base/flagos-base-thead-ppu2.2.1:2.3.0

# ============================================================================
# 阶段 1：构建
# ============================================================================
FROM ${PPU_SDK_IMAGE} AS build

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git make gcc g++ python3 ccache \
    && rm -rf /var/lib/apt/lists/*

# SDK 的 CUDA 兼容层
ARG PPU_ARCH=80
ARG MAYA_TARGETS="maya-ds4"
ARG JOBS=""
ARG MAYA_BACKEND=cuda

ENV CCACHE_DIR=/root/.cache/ccache CCACHE_MAXSIZE=20G CCACHE_COMPILERCHECK=content

COPY . /src

# llama.cpp（ggml 的 CPU 后端）—— 离线构建必须自带 vendor/llama.cpp，不联网
RUN if [ -d /src/vendor/llama.cpp/ggml ]; then \
        mv /src/vendor/llama.cpp /llama.cpp; \
    else \
        echo "ERROR: 缺少 vendor/llama.cpp（内网构建不能联网下载 ggml）" >&2; exit 1; \
    fi

# ---- 通道 A：复用预编译产物（推荐）----
# ds4 引擎里 src/ds4/ds4_iq.cu 单个 TU 在 PPU 后端要编 1 小时以上，重复编译代价太大。
# 把已经编好的二进制放进 vendor/prebuilt/，这一步直接拷走，跳过下面的编译。
ARG PREBUILT=1
COPY vendor/prebuilt/ /prebuilt/
RUN mkdir -p /out/bin \
 && if [ "$PREBUILT" = "1" ] && ls /prebuilt/* >/dev/null 2>&1; then \
        cp /prebuilt/* /out/bin/ && echo "== 使用预编译产物 ==" && ls -lh /out/bin; \
    else \
        touch /out/.need_build; echo "== 没有预编译产物，将从源码编译 =="; \
    fi

# ---- 通道 B：源码编译 ----
RUN set -e; \
    if [ ! -f /out/.need_build ]; then exit 0; fi; \
    . /usr/local/PPU_SDK/envsetup.sh; \
    echo "nvcc: $(which nvcc)"; nvcc --version | tail -1; \
    if [ "$MAYA_BACKEND" = "ppu" ]; then BK="-DMAYA_ENABLE_PPU=ON -DMAYA_PPU_SDK_ROOT=/usr/local/PPU_SDK"; \
    else BK="-DMAYA_ENABLE_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=${PPU_ARCH}"; fi; \
    cmake -S /src -B /build -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release \
        $BK \
        -DMAYA_PORTABLE=ON \
        -DMAYA_NATIVE_EXPERTS=ON \
        -DMAYA_BUILD_TESTS=OFF \
        -DMAYA_GGML_DIR=/llama.cpp \
        -DCMAKE_C_COMPILER_LAUNCHER=ccache \
        -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
        -DCMAKE_CUDA_COMPILER_LAUNCHER=ccache \
    && jobs="${JOBS:-$(( $(nproc) / 2 ))}" && [ "$jobs" -ge 1 ] || jobs=1; \
    ccache --zero-stats >/dev/null; \
    for t in ${MAYA_TARGETS}; do echo "== $t =="; cmake --build /build --target "$t" -j "$jobs"; done; \
    for t in ${MAYA_TARGETS}; do cp "/build/$t" "/out/bin/$t"; done; \
    ccache --show-stats | tail -5

# ============================================================================
# 阶段 2：运行
# ============================================================================
FROM ${PPU_SDK_IMAGE} AS runtime

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 python3-venv python3-pip ca-certificates libgomp1 procps iproute2 curl \
    && rm -rf /var/lib/apt/lists/*

ENV MAYA_UPDATE_CHECK=0 \
    PYTHONUNBUFFERED=1 \
    PATH=/opt/maya/.venv/bin:/usr/local/PPU_SDK/CUDA_SDK/bin:$PATH \
    LD_LIBRARY_PATH=/usr/local/PPU_SDK/CUDA_SDK/lib64:/usr/local/PPU_SDK/lib

WORKDIR /opt/maya
COPY --from=build /src/serve    /opt/maya/serve
COPY --from=build /src/tools    /opt/maya/tools
COPY --from=build /src/data     /opt/maya/data
COPY --from=build /src/maya.py  /opt/maya/maya.py
COPY --from=build /src/maya.sh  /opt/maya/maya.sh
COPY --from=build /src/setup.py /opt/maya/setup.py
COPY --from=build /src/VERSION  /opt/maya/VERSION
COPY --from=build /src/LICENSE* /opt/maya/
COPY --from=build /out/bin      /opt/maya/build
COPY --from=build /llama.cpp   /opt/maya/third_party/llama.cpp
COPY docker/ppu/entrypoint.sh   /usr/local/bin/maya-entrypoint
RUN chmod +x /usr/local/bin/maya-entrypoint

COPY docker/ppu/pkgs.py /usr/local/bin/maya-pkgs
ARG PIP_INDEX_URL=""
RUN chmod +x /usr/local/bin/maya-pkgs \
 && python3 -m venv /opt/maya/.venv \
 && /opt/maya/.venv/bin/pip install -q --upgrade pip \
 && PKGS=$(python3 /usr/local/bin/maya-pkgs /opt/maya/setup.py) \
 && echo "venv packages: $PKGS" \
 && /opt/maya/.venv/bin/pip install -q ${PIP_INDEX_URL:+--index-url ${PIP_INDEX_URL}} $PKGS \
 && /opt/maya/.venv/bin/pip install -q ${PIP_INDEX_URL:+--index-url ${PIP_INDEX_URL}} cmake ninja "tokenizers<1" \
 && /opt/maya/.venv/bin/python -c "import json,pathlib; pathlib.Path('/opt/maya/.venv/.strata-pip.json').write_text(json.dumps(['numpy','jinja2','regex','pyyaml','tqdm','requests','cmake','ninja','pillow','psutil','jsonschema>=4.18,<5','tokenizers<1']))"

# ---- 瘦身：删掉编译期/无关组件（运行期只需 CUDA_SDK/lib64 与 ppu-smi）----
# SLIM=0 关闭；SLIM=1 默认。
# 判定依据（实测）：maya-ds4 的 ldd 只有 libcudart/libcublas/libcublasLt（来自 CUDA_SDK/lib64）
# 与 libc/libm/libstdc++；不含 mkl、nccl、pccl。编译器类二进制只在构建机需要。
ARG SLIM=1
RUN set -eux; \
    if [ "$SLIM" != "0" ]; then \
      rm -rf /root/.cache /root/.wget-hsts /root/.python_history /root/.bash_history /root/.viminfo; \
      rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* /var/tmp/*; \
      rm -rf /usr/share/doc/* /usr/share/man/* /usr/share/info/*; \
      rm -rf /usr/local/PPU_SDK/asight; \
      rm -rf /usr/local/ppu-sdk-samples /usr/local/PPU_SDK/samples; \
      rm -rf /usr/local/pccl /usr/local/comm_tools; \
      rm -rf /usr/local/lib/libmkl_*; \
      rm -rf /usr/local/PPU_SDK/targets/x86_64-linux/include; \
      rm -rf /usr/local/PPU_SDK/CUDA_SDK/include /usr/local/PPU_SDK/CUDA_SDK/nvvm \
             /usr/local/PPU_SDK/CUDA_SDK/compute-sanitizer /usr/local/PPU_SDK/CUDA_SDK/extras; \
      find /usr/local/PPU_SDK -name '*.a' -delete; \
      find /usr/local/PPU_SDK -name '*.bc' -delete; \
      find /usr/local/PPU_SDK/bin /usr/local/PPU_SDK/CUDA_SDK/bin -maxdepth 1 -type f -size +20M -delete || true; \
      find / -xdev -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true; \
      echo "--- 瘦身完成 ---"; du -sh /usr/local/PPU_SDK /usr/local/lib 2>/dev/null || true; \
    fi

VOLUME ["/models", "/data"]
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/maya-entrypoint"]
