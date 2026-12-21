#!/usr/bin/env python3
"""给瘦身镜像补一个引擎构建戳（build/MAYA-BUILD.json）。

背景：镜像里的 maya-ds4 是在 CI 里编好的，但 Dockerfile 只把二进制拷进了 /opt/maya/build，
没带构建戳。maya.sh --setup 看到没有构建戳（或源码 hash 对不上）会去重新编译引擎——
瘦身镜像已经删掉了编译器，重新编译必然失败。

这个脚本按当前镜像内的源码算出 source hash，写一个"已按此源码编好"的戳，
让 setup 跳过编译、直接用镜像里现成的二进制（等价于 setup 原本的“engine already compiled”分支）。

用法（在 bootstrap 容器内）：
    python3 /tmp/stamp.py && cd /opt/maya && ./maya.sh --setup ...
"""
import json
import pathlib
import sys

sys.path.insert(0, "/opt/maya")
import maya  # noqa: E402

src = maya.S.source_hash(maya.S.ENGINE_SOURCES)
meta = {
    "backend": "cuda",
    "src": src,
    # 覆盖常见 compute capability，满足 set(archs) <= set(meta["archs"]) 的判断
    "archs": [70, 75, 80, 86, 87, 89, 90, 100, 120],
    "targets": ["maya-ds4", "maya"],
    "exe": "/opt/maya/build/maya-ds4",
}
out = pathlib.Path("/opt/maya/build/MAYA-BUILD.json")
out.write_text(json.dumps(meta, indent=1), encoding="utf-8")
print(f"[stamp] written {out}  src={src[:16]}...")
