#!/usr/bin/env python3
"""打印 maya setup.py 里 PY_PACKAGES 的依赖列表（供 Dockerfile 装 venv 用）。

用法： python3 maya-pkgs.py /opt/maya/setup.py
说明： 单独一个文件而不用 Dockerfile 里的 heredoc —— 旧版 legacy builder 不认 heredoc，
       会报 "unknown instruction: )"。
"""
import pathlib
import re
import sys

SKIP = {"cmake", "ninja"}  # 构建工具，运行期用不到

path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "/opt/maya/setup.py")
src = path.read_text(encoding="utf-8", errors="ignore")
m = re.search(r"PY_PACKAGES\s*=\s*\[(.*?)\]", src, re.S)
pkgs = re.findall(r"[\"']([^\"']+)[\"']", m.group(1)) if m else []
print(" ".join(p for p in pkgs if p not in SKIP))
