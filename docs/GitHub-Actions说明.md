# GitHub Actions 说明（fork 里的 7 个 workflow）

仓库 `WeiNook/project-maya-docker` 是从上游 `mw00/project-maya` fork 来的，所以 **上游自带的 CI 全在**，
每次 push 都会跟着跑一遍、在 fork 里又必然跑不过（缺上游的环境/我们改了源码），看起来就是"一堆红叉"。
2026-12-26 已把它们改成**只手动触发**，只留 PPU 相关的一条自动跑。

## 一览

| Workflow 文件 | 名字 | 用途 | 原来的触发 | 现在 | fork 需要吗 |
|---|---|---|---|---|---|
| `ppu-image.yml` | PPU 镜像构建 | 编译 `maya-ds4` → 单层瘦身镜像 → 推 GHCR + 出 tar.zst artifact | 打 tag `ppu-v*`；或手动 Run workflow | **不变**（自动） | ✅ 唯一需要的 |
| `tests.yml` | tests | 上游的 Python 测试、Intel Arc SYCL 源码检查、Qwen4 检查（无 GPU） | 每次 push / PR | **仅手动** | ❌ 上游 CI，fork 改了 `ds4_iq.cu`/`CMakeLists.txt` 会被它判失败 |
| `macos.yml` | macos | 在 macOS runner 上编 Metal 引擎 | 每次 push / PR | **仅手动** | ❌ |
| `badges.yml` | badges | 每天定时刷 README 下载徽章（写 `badges` 分支） | 每天 03:17 UTC | **仅手动** | ❌ 只是每日噪音 |
| `qwen4moe-gpu-build.yml` | qwen4moe-gpu-build | Qwen4 引擎在各家 GPU 镜像里编译检查 | 只对 `qwen4moe**` 分支 / PR 标签 / 手动 | 不变 | ❌ 不会在普通 push 触发 |
| `qwen4moe-windows-build.yml` | qwen4moe-windows-build | Qwen4 引擎的 Windows 构建 | 只对 `qwen4moe**` 分支 / PR 标签 / 手动 | 不变 | ❌ 同上 |
| `docker-ghcr.yml` | Build Project Maya Docker image (A10) | 旧的 v1.1.x 打包（NVIDIA A10、A 卡） | 仅手动 | 不变 | ⚠️ 历史遗留，不用；可删 |

## 为什么会"每次提交一堆"其实只有 2~3 条

GitHub 的语义：

- `on: push` **不带任何过滤** = 所有分支 + 所有 tag 都触发 → 我们一次 `git push main` + `git push tag` 会各触发一次，**一次推送变成 2 条 tests + 2 条 macos**
- `on: push: tags: [ppu-v*]` 只对 `ppu-v*` 的 tag 触发 → 只有 `PPU 镜像构建` 这一条

所以以前每次同步代码推 main，就会多出 4 条必红的 `tests`/`macos`；打 `ppu-v*` tag 再多 2 条。加上 `badges` 每天 1 条，Actions 页就全是红了。**真正有用、且成功的只有 `PPU 镜像构建`**（例如 `#7`，49 分钟，成功）。

## 现在的触发方式

| 想做什么 | 怎么触发 |
|---|---|
| 重新编 PPU 镜像（常规） | 由我打 tag：`git tag -f ppu-vX.Y.Z && git push -f origin refs/tags/ppu-vX.Y.Z` → 自动跑 `PPU 镜像构建` |
| 手动跑 PPU 构建（带参数） | 仓库 **Actions → PPU 镜像构建 → Run workflow**，选分支 `main`，参数见下 |
| 手动跑上游测试/macOS | Actions 里点对应 workflow → Run workflow（默认不再自动） |

`PPU 镜像构建` 的 Run workflow 参数：`sdk_image`（默认 2.2.1）、`ppu_arch`（80）、`targets`（`maya-ds4`）、`push_ghcr`（推 GHCR）、`export_tar`（出 tar.zst）、`slim`（瘦身，默认开）。

## 改回去的方法

`tests.yml` / `macos.yml` / `badges.yml` 的 `on:` 里被注释掉的行恢复即可，例如 `tests.yml`：

```yaml
on:
  # push:
  # pull_request:
  workflow_dispatch:
```

去掉 `#` 就恢复自动。要彻底删掉某个 workflow，直接删 `.github/workflows/<文件>`。

## 产物在哪

- **GHCR**：`ghcr.io/weinook/project-maya-docker/maya-ppu`
  - 默认标签 `<版本>-zw610e` / `-slim` / `latest` = 单层瘦身（`nerdctl pull` ~4.1GB）
  - `<版本>-zw610e-layered` = 分层完整（~16GB 层数据）
- **Actions → 该次 run → Artifacts**：`maya-ppu-tar-parts-<run号>`，含 `…-image.tar.zst` 分卷 + sha256
