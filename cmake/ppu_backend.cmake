# ============================================================================
# 真武 PPU 后端（T-Head SAIL / PPU SDK）
#
# 与 CUDA 构建的关系：**源码是同一份 .cu**，换的是编译器与运行库。
#   - 编译器：ppu-clang（基于 clang/LLVM，按 CUDA C/C++ 语义驱动）
#   - 运行库：SDK 提供的 CUDA 兼容 runtime + acBLAS
#   - 差异：不支持 inline PTX / Texture / Surface，且不产出 PTX
#     ⇒ 定义 MAYA_NO_PTX，让所有张量核/异步拷贝快路径在编译期关闭。
#        这与 HIP 构建"放弃 WMMA、走可移植 kernel"是同一个取舍，
#        代价是 prefill 慢（详见 docs/PPU-maya-方案评估与设计.md §5）。
#
# 用法：
#   cmake -DMAYA_ENABLE_PPU=ON -DMAYA_PPU_SDK_ROOT=/usr/local/PPU_SDK \
#         -DMAYA_PPU_ARCH=sm_80 ...
#   （容器内先 source $MAYA_PPU_SDK_ROOT/envsetup.sh）
# ============================================================================

# ---- 1. 找 SDK --------------------------------------------------------------
if(NOT DEFINED MAYA_PPU_SDK_ROOT OR MAYA_PPU_SDK_ROOT STREQUAL "")
  if(DEFINED ENV{PPU_SDK_ROOT} AND NOT "$ENV{PPU_SDK_ROOT}" STREQUAL "")
    set(MAYA_PPU_SDK_ROOT "$ENV{PPU_SDK_ROOT}")
  else()
    foreach(_p /usr/local/PPU_SDK /opt/PPU_SDK /usr/local/alixpu)
      if(EXISTS "${_p}/include")
        set(MAYA_PPU_SDK_ROOT "${_p}")
        break()
      endif()
    endforeach()
  endif()
endif()
if(NOT DEFINED MAYA_PPU_SDK_ROOT OR MAYA_PPU_SDK_ROOT STREQUAL "")
  message(FATAL_ERROR
    "Maya/PPU: 找不到 PPU SDK。请显式指定 -DMAYA_PPU_SDK_ROOT=/path/to/PPU_SDK，"
    "或在 SDK 的 shell 里先 `source <SDK>/envsetup.sh`（它会设置 PPU_SDK_ROOT）。")
endif()
if(NOT EXISTS "${MAYA_PPU_SDK_ROOT}/include")
  message(FATAL_ERROR "Maya/PPU: ${MAYA_PPU_SDK_ROOT} 下没有 include/，这不是一个 PPU SDK 根目录。")
endif()
message(STATUS "Maya/PPU: SDK root = ${MAYA_PPU_SDK_ROOT}")

# ---- 2. 目标架构 ------------------------------------------------------------
# 真实取值由 tools/ppu_probe.sh 的能力矩阵给出（看 ppu-clang 接受哪种 -arch 写法）。
# 先按 CUDA 习惯名占位；cmake 只是把它透传给编译器。
set(MAYA_PPU_ARCH "sm_80" CACHE STRING "PPU target architecture passed to the compiler")

# ---- 3. 编译器 --------------------------------------------------------------
# 优先 ppu-clang；若该 SDK 提供 nvcc 兼容包装（CUDA SDK Wrapper），用 MAYA_PPU_USE_NVCC=ON 切换。
option(MAYA_PPU_USE_NVCC "Use the SDK's nvcc-compatible wrapper instead of ppu-clang" OFF)

set(_ppu_compiler "")
foreach(_c ppu-clang ppu-clang++ nvcc ppu-nvcc)
  if(EXISTS "${MAYA_PPU_SDK_ROOT}/bin/${_c}")
    if(MAYA_PPU_USE_NVCC AND NOT _c MATCHES "nvcc")
      continue()
    endif()
    set(_ppu_compiler "${MAYA_PPU_SDK_ROOT}/bin/${_c}")
    break()
  endif()
endforeach()
if(_ppu_compiler STREQUAL "")
  message(FATAL_ERROR
    "Maya/PPU: ${MAYA_PPU_SDK_ROOT}/bin 下找不到 ppu-clang / nvcc。"
    "把 SDK 的编译器路径用 -DCMAKE_CUDA_COMPILER=... 直接指定也可以。")
endif()
if(NOT DEFINED CMAKE_CUDA_COMPILER OR CMAKE_CUDA_COMPILER STREQUAL "")
  set(CMAKE_CUDA_COMPILER "${_ppu_compiler}" CACHE FILEPATH "PPU CUDA-source compiler" FORCE)
endif()
message(STATUS "Maya/PPU: compiler = ${CMAKE_CUDA_COMPILER}")

# PPU 不是 NVIDIA，CMake 的 CUDA 架构校验（sm_80 白名单等）必须让开
set(CMAKE_CUDA_ARCHITECTURES "${MAYA_PPU_ARCH}" CACHE STRING "" FORCE)
enable_language(CUDA)
set(CMAKE_CUDA_STANDARD 17)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)

# ---- 4. 运行库 --------------------------------------------------------------
# 名字可能因 SDK 版本不同：cudart / libcudart / hggc；acblas / libacblas。
set(_ppu_lib_dirs
    "${MAYA_PPU_SDK_ROOT}/lib64"
    "${MAYA_PPU_SDK_ROOT}/lib"
    "${MAYA_PPU_SDK_ROOT}/lib/x86_64-linux-gnu")
foreach(_d IN LISTS _ppu_lib_dirs)
  if(EXISTS "${_d}")
    list(APPEND CMAKE_LIBRARY_PATH "${_d}")
  endif()
endforeach()

find_library(PPU_RUNTIME_LIB NAMES cudart libcudart hggc cuda
             PATHS ${_ppu_lib_dirs} NO_DEFAULT_PATH)
find_library(PPU_BLAS_LIB    NAMES acblas libacblas cublas
             PATHS ${_ppu_lib_dirs} NO_DEFAULT_PATH)
if(NOT PPU_RUNTIME_LIB)
  file(GLOB _ppu_ls "${MAYA_PPU_SDK_ROOT}/lib64/*.so*")
  message(FATAL_ERROR
    "Maya/PPU: 在 ${MAYA_PPU_SDK_ROOT}/lib64 找不到 CUDA 兼容 runtime（cudart/hggc）。\n"
    "该目录下实际有：\n  ${_ppu_ls}\n"
    "请把正确的库名加到 cmake/ppu_backend.cmake 的 find_library(NAMES ...)。")
endif()
if(NOT PPU_BLAS_LIB)
  message(STATUS "Maya/PPU: 没有找到 acBLAS；若引擎用到 cuBLAS 会链接失败")
endif()
message(STATUS "Maya/PPU: runtime = ${PPU_RUNTIME_LIB}")
if(PPU_BLAS_LIB)
  message(STATUS "Maya/PPU: blas    = ${PPU_BLAS_LIB}")
endif()

# CMake 原生 CUDA 规则要求一个 imported target 名，才能给 .cpp 也带上 include
add_library(maya_ppu_runtime INTERFACE)
target_include_directories(maya_ppu_runtime INTERFACE
  "${MAYA_PPU_SDK_ROOT}/include")
target_compile_definitions(maya_ppu_runtime INTERFACE
  MAYA_USE_PPU=1
  MAYA_NO_PTX=1)
target_link_libraries(maya_ppu_runtime INTERFACE ${PPU_RUNTIME_LIB})
if(PPU_BLAS_LIB)
  target_link_libraries(maya_ppu_runtime INTERFACE ${PPU_BLAS_LIB})
endif()

# ---- 5. 交给主 CMakeLists 的三个变量 ---------------------------------------
set(_maya_gpu_runtime_target maya_ppu_runtime)
if(PPU_BLAS_LIB)
  set(_maya_gpu_blas_target ${PPU_BLAS_LIB})
else()
  set(_maya_gpu_blas_target "")
endif()
set(_maya_gpu_include_directories "${MAYA_PPU_SDK_ROOT}/include")

message(STATUS "Maya/PPU: arch=${MAYA_PPU_ARCH} NO_PTX=ON (tensor-core fast paths off)")
