#!/usr/bin/env bash
# ============================================================================
# ppu_probe.sh — 真武 PPU 主机环境自检 / 能力探针（只读，不改动系统）
#
# 用途：maya(Strata) 要移植到 PPU，需要先把"这台机器到底是什么"钉死：
#       SDK 版本、编译器能力（inline PTX / wmma / cp.async 是否可编译）、
#       设备属性（warpSize、sharedMem、SM 数、算力）、P2P、带宽、NVMe 随机读。
#       这些数据在公开文档里查不到，只能在真机上探。
#
# 用法：
#   sudo bash ppu_probe.sh                 # 全量
#   bash ppu_probe.sh --no-bench           # 跳过带宽/IO 压测（快，约 20 秒）
#   bash ppu_probe.sh --out /tmp/ppu.txt   # 指定报告路径
#
# 输出：终端 + /var/log/ppu-probe-<host>-<date>.txt（无权限时落到 /tmp）
# 说明：脚本对每一步失败都容忍，缺失项记录为 MISSING，不会中断。
# ============================================================================
set -u +e

OUT=""
NO_BENCH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --no-bench) NO_BENCH=1; shift ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1"; exit 2 ;;
  esac
done

HOST=$(hostname)
DATE=$(date +%Y%m%d-%H%M)
[ -n "$OUT" ] || OUT="/var/log/ppu-probe-$HOST-$DATE.txt"
mkdir -p "$(dirname "$OUT")" 2>/dev/null || OUT="/tmp/ppu-probe-$HOST-$DATE.txt"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# ---------- 小工具 ----------
sec()  { printf '\n\n===== %s =====\n' "$*" | tee -a "$OUT"; }
run()  { printf '$ %s\n' "$*" | tee -a "$OUT"; ( eval "$@" ) 2>&1 | tee -a "$OUT" | head -60; }
miss() { printf 'MISSING: %s\n' "$*" | tee -a "$OUT"; }
have() { command -v "$1" >/dev/null 2>&1; }

# 记录编译探针结果到矩阵
declare -a CAP_ROWS=()
cap() { CAP_ROWS+=("$1|$2|${3:0:48}"); }

echo "PPU probe on $HOST at $DATE" | tee -a "$OUT"

# ============================================================================
sec "1. 主机 / 操作系统 / 内核"
run "cat /etc/os-release | head -6"
run "uname -a"
run "lscpu | grep -E 'Model name|Socket|Core|Thread|NUMA|^CPU\(s\)' | head -10"
run "free -h"
run "numactl --hardware 2>/dev/null | head -12 || echo 'numactl 未安装'"
printf '\n[优点关注] Kylin 内核版本是否在 PPU KMD 适配范围内(Ubuntu/CentOS/Anolis/Alinux)\n' | tee -a "$OUT"

# ============================================================================
sec "2. PCIe 上的 PPU 设备（lspci 直读，绕过驱动）"
run "lspci -nn 2>/dev/null | grep -i -E 'processing|acceler|alibaba|alixpu|zhenwu|ppu' || echo 'lspci 未见 PPU'"
run "lspci -vv 2>/dev/null | grep -i -B2 -A8 'alixpu\|zhenwu\|processing accel' | head -60"
printf '\n[关键] 记录 vendor:device ID 与 Link Width/Speed（PCIe 4.0/5.0 x16 是否协商到位）\n' | tee -a "$OUT"

# ============================================================================
sec "3. 内核驱动（KMD）"
run "lsmod | grep -i -E 'alixpu|ppu|hggc' || echo '无相关内核模块'"
run "ls -l /dev | grep -i -E 'alixpu|ppu|hggc' || echo '无 /dev 设备节点'"
run "ls -l /dev/alixpu* 2>/dev/null"
run "modinfo alixpu 2>/dev/null | head -12 || echo 'modinfo 无 alixpu'"
run "dmesg 2>/dev/null | grep -i -E 'alixpu|ppu|hggc' | tail -20"
run "dpkg -l 2>/dev/null | grep -i -E 'alixpu|ppu|hggc' | head -10 || rpm -qa 2>/dev/null | grep -i -E 'alixpu|ppu' | head -10"

# ============================================================================
sec "4. PPU-SMI（设备清单 + 版本 + 拓扑）"
for t in ppu-smi alixpu-smi xpu-smi; do
  if have "$t"; then
    run "$t --version"
    run "$t"
    run "$t -q 2>/dev/null | head -120"
    run "$t topo -m 2>/dev/null | head -40"
    run "$t -L 2>/dev/null || $t -l 2>/dev/null"
    break
  fi
done
have ppu-smi || miss "ppu-smi（驱动没装或不在 PATH）"

# ============================================================================
sec "5. PPU SDK / 工具链"
for d in /usr/local/PPU_SDK /opt/PPU_SDK /usr/local/alixpu /opt/alixpu; do
  [ -d "$d" ] && { echo "found $d" | tee -a "$OUT"; ls "$d" | head -20 | tee -a "$OUT"; }
done
run "cat /usr/local/PPU_SDK/release.yaml 2>/dev/null | head -20"
run "cat /usr/local/PPU_SDK/version.txt 2>/dev/null"
run "ls /usr/local/PPU_SDK/*/bin 2>/dev/null | head -40"
for c in ppu-clang ppu-clang++ hgcc nvcc ppu-nvcc; do
  have "$c" && { echo "--- $c ---" | tee -a "$OUT"; run "$c --version"; }
done
run "echo \$PPU_SDK_PATH \$LD_LIBRARY_PATH | tr ':' '\\n' | head -20"
printf '\n[说明] 官方口径：编译器为基于 clang/llvm 的 ppu-clang，支持 CUDA C/C++ 源码，\n        最高兼容 CUDA 12.9(v2.0)/13.0(SDK2.1)，另提供 CUDA SDK Wrapper 以保留 nvcc 编译方式。\n' | tee -a "$OUT"

# ============================================================================
sec "6. 容器运行时"
run "docker version --format '{{.Server.Version}}'"
run "cat /etc/docker/daemon.json 2>/dev/null"
run "docker info 2>/dev/null | grep -i -E 'runtime|nvidia|ppu|alixpu' "
run "ls /etc/ | grep -i -E 'ppu|alixpu|container' "
run "systemctl list-units --type=service 2>/dev/null | grep -i -E 'ppu|docker' | head -10"
printf '\n[参考] 已知可用写法（FlagGems/FlagTree 公开文档）：\n  docker run --device=/dev/alixpu --device=/dev/alixpu_ctl \\\n    --device=/dev/alixpu_ppu0 --device=/dev/alixpu_ppu1 ... \\\n    -e UMD_PLATFORM_TYPE=1 -e HGGC_DRIVER_CANDIDATE=UMD ...\n  SDK 2.x 用 --device=/dev/alixpu_ppuN + CUDA_VISIBLE_DEVICES 选卡。\n' | tee -a "$OUT"

# ============================================================================
sec "7. 编译器能力矩阵（逐个特性独立编译，判定 maya 哪些快路径能留下）"
CC=""
for c in ppu-clang ppu-clang++; do have "$c" && { CC=$c; break; }; done
if [ -z "$CC" ]; then
  miss "ppu-clang 不存在，跳过能力矩阵"
else
  echo "探针编译器: $(command -v $CC)" | tee -a "$OUT"
  run "$CC --help 2>&1 | grep -i -E 'cuda-gpu-arch|offload-arch|arch=|gpu-arch|mcpu' | head -20"

  # maya 的 ds4/glm 快路径里真实出现的构造，逐个验证
  probe() {  # probe <名字> <源码>
    local name="$1" src="$2" f="$WORK/$1.cu" logf="$WORK/$1.log"
    printf '%s\n' "$src" > "$f"
    local flags=""
    # 依次尝试几种 arch 传参，记录第一种成功的
    for fl in "" "--cuda-gpu-arch=sm_80" "-arch=sm_80" "--offload-arch=sm_80"; do
      if $CC $fl -c "$f" -o "$WORK/$name.o" >"$logf" 2>&1; then
        cap "$name" "OK" "${fl:-（无 arch 参数）}"; return 0
      fi
    done
    cap "$name" "FAIL" "$(grep -i -m1 'error' "$logf" | cut -c1-60)"
    return 1
  }

  H='#include <cuda_runtime.h>
#include <cstdio>
'

  probe "basic_vectorAdd" "$H
__global__ void k(float*a){ int i=threadIdx.x; a[i]=a[i]*2.f; }
int main(){ float*h=0; cudaMalloc(&h,256); k<<<1,32>>>(h); cudaDeviceSynchronize();
 printf(\"%s\\n\", cudaGetErrorString(cudaGetLastError())); return 0; }"

  probe "device_props" "$H
int main(){ cudaDeviceProp p{}; cudaGetDeviceProperties(&p,0);
 printf(\"name=%s warpSize=%d smCount=%d smemBlock=%zu smemOptin=%zu regs=%d maxThreads=%d cc=%d.%d memBusWidth=%d memClock=%dMHz managed=%d unified=%d\\n\",
  p.name,p.warpSize,p.multiProcessorCount,(size_t)p.sharedMemPerBlock,(size_t)p.sharedMemPerBlockOptin,
  p.regsPerBlock,p.maxThreadsPerBlock,p.major,p.minor,p.memoryBusWidth,p.memoryClockRate/1000,
  (int)p.managedMemory,(int)p.unifiedAddressing); return 0; }"

  probe "shfl_sync" "$H
__global__ void k(float*a){ float v=a[threadIdx.x];
 for(int o=16;o>0;o>>=1) v=fmaxf(v,__shfl_xor_sync(0xffffffffu,v,o));
 a[threadIdx.x]=v; }
int main(){ float*h=0; cudaMalloc(&h,256); k<<<1,32>>>(h); cudaDeviceSynchronize(); return 0; }"

  probe "dp4a_int8" "$H
__global__ void k(int*a,const signed char*b,const signed char*c){ a[0]=__dp4a(*(const int*)b,*(const int*)c,0); }
int main(){ return 0; }"

  probe "bf16_half" "$H
#include <cuda_bf16.h>
__global__ void k(__nv_bfloat16*a,__half*b){ a[0]=__float2bfloat16(__half2float(b[0])); }
int main(){ return 0; }"

  probe "cp_async" "$H
__global__ void k(const float*g){
 __shared__ float s[16];
 unsigned sa=(unsigned)__cvta_generic_to_shared(s);
 asm volatile(\"cp.async.cg.shared.global [%0], [%1], 16;\\n\"::\"r\"(sa),\"l\"(g));
 asm volatile(\"cp.async.commit_group;\\n\"::);
 asm volatile(\"cp.async.wait_group 0;\\n\"::); }
int main(){ return 0; }"

  probe "mma_sync_int8" "$H
__global__ void k(const int*a){
 int d0=0,d1=0,d2=0,d3=0;
 asm volatile(\"mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {%0,%1,%2,%3}, {%4,%5,%6,%7}, {%8,%9}, {%0,%1,%2,%3};\\n\"
  : \"+r\"(d0),\"+r\"(d1),\"+r\"(d2),\"+r\"(d3) : \"r\"(a[0]),\"r\"(a[1]),\"r\"(a[2]),\"r\"(a[3]),\"r\"(a[4]),\"r\"(a[5])); }
int main(){ return 0; }"

  probe "wmma_f16" "$H
#include <mma.h>
using namespace nvcuda;
__global__ void k(const half*a,const half*b,float*c){
 wmma::fragment<wmma::matrix_a,16,16,16,half,wmma::row_major> A;
 wmma::fragment<wmma::matrix_b,16,16,16,half,wmma::col_major> B;
 wmma::fragment<wmma::accumulator,16,16,16,float> C;
 wmma::fill_fragment(C,0.f);
 wmma::load_matrix_sync(A,a,16); wmma::load_matrix_sync(B,b,16);
 wmma::mma_sync(C,A,B,C); wmma::store_matrix_sync(c,C,16,wmma::mem_row_major); }
int main(){ return 0; }"

  probe "texture_surface" "$H
__global__ void k(cudaSurfaceObject_t s){ surf2Dwrite<float>(1.f,s,0,0); }
int main(){ return 0; }"

  probe "vmm_cumem" "$H
int main(){ CUdeviceptr p=0; CUmemGenericAllocationHandle h{};
 size_t sz=1ull<<20; CUmemAllocationProp pr{};
 pr.type=CU_MEM_ALLOCATION_TYPE_PINNED; pr.location.type=CU_MEM_LOCATION_TYPE_DEVICE; pr.location.id=0;
 CUresult r=cuMemGetAllocationGranularity(&sz,&pr,CU_MEM_ALLOC_GRANULARITY_MINIMUM);
 printf(\"granularity=%zu r=%d\\n\",sz,r); return 0; }"

  probe "peer_access" "$H
int main(){ int n=0; cudaGetDeviceCount(&n); printf(\"devices=%d\\n\",n);
 if(n>1){ int can=0; cudaDeviceCanAccessPeer(&can,0,1); printf(\"canAccessPeer(0,1)=%d\\n\",can);
  cudaError_t e=cudaDeviceEnablePeerAccess(1,0); printf(\"enablePeerAccess=%s\\n\",cudaGetErrorString(e)); }
 return 0; }"

  printf '\n%-22s %-6s %s\n' "特性" "结果" "备注/gen" | tee -a "$OUT"
  printf '%s\n' "------------------------------------------------------------" | tee -a "$OUT"
  for r in "${CAP_ROWS[@]}"; do
    printf '%-22s %-6s %s\n' "${r%%|*}" "$(echo "$r"|cut -d'|' -f2)" "$(echo "$r"|cut -d'|' -f3)" | tee -a "$OUT"
  done
  # 保留 device_props 的原始输出（最关键）
  [ -f "$WORK/device_props.o" ] && run "echo '(device_props 需链接运行，见下节)'"
fi

# ============================================================================
sec "8. 运行时属性实测（编译并运行 device_props）"
if [ -n "$CC" ]; then
  if $CC "$WORK/device_props.cu" -o "$WORK/device_props" >>"$OUT" 2>&1 \
     || $CC --cuda-gpu-arch=sm_80 "$WORK/device_props.cu" -o "$WORK/device_props" >>"$OUT" 2>&1; then
    run "$WORK/device_props"
    printf '\n[判读] warpSize 决定 maya 的 warp 级归约是否成立（CUDA/HIP 都是 32）；\n       smCount/sharedMemPerBlockOptin 决定 tile 与 experts 缓存策略；\n       cc(major.minor) 决定 ds4 的 tc_ok()/pdl 门控是否会被误触发。\n' | tee -a "$OUT"
  else
    miss "device_props 编译或运行失败（见上方日志）"
  fi
fi

# ============================================================================
if [ "$NO_BENCH" = "0" ]; then
sec "9. 带宽 / 容量实测（估算 token/s 上限）"
if [ -n "$CC" ]; then
cat > "$WORK/bw.cu" <<'EOF'
#include <cuda_runtime.h>
#include <cstdio>
#include <vector>
__global__ void rd(const float4* p, size_t n4, float* out){
  size_t i = (size_t)blockIdx.x*blockDim.x + threadIdx.x, stride = (size_t)gridDim.x*blockDim.x;
  float s=0; for(; i<n4; i+=stride){ float4 v=p[i]; s+=v.x+v.y+v.z+v.w; }
  if(s==12345.678f) out[0]=s;
}
int main(){
  for(int d=0; d<4; ++d){
    cudaSetDevice(d);
    size_t bytes=8ull<<30; void* p=nullptr;
    if(cudaMalloc(&p,bytes)!=cudaSuccess){ printf("dev%d: 8GiB 分配失败\n",d); continue; }
    float4* q=(float4*)p; size_t n4=bytes/16;
    cudaMemset(p,0,bytes);
    float* o=nullptr; cudaMalloc(&o,4);
    cudaEvent_t a,b; cudaEventCreate(&a); cudaEventCreate(&b);
    // 预热
    rd<<<240,256>>>(q,n4,o); cudaDeviceSynchronize();
    cudaEventRecord(a);
    for(int r=0;r<4;++r) rd<<<240,256>>>(q,n4,o);
    cudaEventRecord(b); cudaEventSynchronize(b);
    float ms=0; cudaEventElapsedTime(&ms,a,b);
    printf("dev%d 读带宽: %.1f GB/s (%.2f ms/8GiB)\n", d, (double)(4ull*bytes)/(ms*1e6), ms/4);
    // H2D
    std::vector<char> h(1<<28);
    cudaEventRecord(a); for(int r=0;r<4;++r) cudaMemcpy(p,h.data(),h.size(),cudaMemcpyHostToDevice);
    cudaEventRecord(b); cudaEventSynchronize(b); cudaEventElapsedTime(&ms,a,b);
    printf("dev%d H2D: %.2f GB/s\n", d, (double)(4ull*h.size())/(ms*1e6));
    cudaFree(o); cudaFree(p);
  }
  return 0;
}
EOF
  if $CC "$WORK/bw.cu" -o "$WORK/bw" >>"$OUT" 2>&1 || $CC --cuda-gpu-arch=sm_80 "$WORK/bw.cu" -o "$WORK/bw" >>"$OUT" 2>&1; then
    run "$WORK/bw"
  else
    miss "带宽探针编译失败"
  fi
else
  miss "无 ppu-clang，跳过带宽"
fi

printf '\n-- NVMe 随机读（Engram 表 161GB 走 SSD，随机读 IOPS 直接决定 DS4 延迟）--\n' | tee -a "$OUT"
run "lsblk -d -o NAME,ROTA,MODEL,SIZE | head -20"
run "df -h / /data /mnt 2>/dev/null | head -6"
run "dd if=/dev/zero of=$WORK/wtest bs=1M count=1024 oflag=direct 2>&1 | tail -1"
run "dd if=$WORK/wtest of=/dev/null bs=1M iflag=direct 2>&1 | tail -1"
run "python3 -c \"
import os,time
p='$WORK/nvme.bin'
open(p,'wb').write(b'\\0'*(256<<20)); os.sync()
fd=os.open(p,os.O_RDONLY|os.O_DIRECT)
import mmap
buf=mmap.mmap(-1,4096)
n=4000; t=time.time(); off=0
for i in range(n):
    os.lseek(fd, (i*4096*7) % (256<<20), 0); os.readv(fd,[buf]); off+=4096
dt=time.time()-t
print('4K 随机读: %.0f IOPS, %.2f ms/次' % (n/dt, dt/n*1000))
os.close(fd); os.remove(p)
\" 2>&1 | tail -3"
fi

# ============================================================================
sec "10. 汇总"
printf '报告: %s\n' "$OUT" | tee -a "$OUT"
printf '请把本文件回传，用于确定 PPU 后端的门控策略与量化档位。\n' | tee -a "$OUT"
printf '\n判读要点：\n' | tee -a "$OUT"
printf ' 1) device_props 里 warpSize/smCount/cc/sharedMemPerBlockOptin —— 决定 kernel 改造面\n' | tee -a "$OUT"
printf ' 2) 能力矩阵里 cp_async / mma_sync_int8 / wmma_f16 若 FAIL —— ds4 需走非张量核回退路径\n' | tee -a "$OUT"
printf ' 3) peer_access 若为 0 —— 4 卡不能做 TP，必须按层/专家分片，跨卡只走 host 内存\n' | tee -a "$OUT"
printf ' 4) 带宽 x 4 卡 —— 估算 decode 上限；NVMe 4K IOPS —— 估算 Engram 流式读取地板\n' | tee -a "$OUT"
echo
echo "done -> $OUT"
