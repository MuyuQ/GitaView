# GitaView 使用与构建指南

[返回首页](../README.md) · [第一次使用](#第一次使用) · [分叉示例](#读懂分叉) · [平台要求](#当前平台状态) · [开发与测试](#开发依赖)

## 先看哪些仓库

在[八仓样本](../contracts/native/v1/fixtures/snapshot-mixed-8.json)中，浮窗的关注列表把读取失败的 `ci-runner` 排在第一位，接下来是已分叉的 `backend-api`，再看远端领先的 `docs-site` 和本地领先的 `mobile-app`。

[![八个示例仓库的处理顺序：四个进入关注列表，另外两个已同步、两个未比较](figures/repo-triage.svg)](figures/repo-triage.svg)

**为什么列表有 4 项，「需关注」却只有 2 项？** 「需关注」只统计读取失败和已分叉的仓库。浮窗列表还包括待拉取和待推送的仓库，所以这个例子里有 4 项。两个已同步、两个未比较的仓库不在列表里。

本页和项目首页的图都是示意图，不是桌面截图。仓库名、状态和提交数来自虚构测试数据，列表顺序由 [Rust 核心](../crates/gitaview-core/src/summary.rs) 计算。示例文件无需导入应用。可以用[契约测试核对示例](#核对八仓示例)。

## 第一次使用

1. 在 Flutter 版的「设置 → 仓库设置」里选「添加仓库…」，或用「扫描目录…」找出候选，再勾选要管理的项目。扫描遇到仓库就停止向下查找；如果子仓库没出现，直接添加它的根目录。移除管理记录不会删除磁盘文件。
2. 仓库同名时，在列表中填写别名，按回车或移开焦点即可保存。例如 `docs（帮助中心）` 既能搜到 `docs`，也能搜到「帮助中心」。别名不会改目录名、分支或 Git 远端。
3. 回到主列表，先看「读取失败」和「已分叉」。搜索可以匹配名称、别名、路径、分支和组名。全局摘要覆盖所有仓库，状态计数只跟着分组变化；搜索只缩小行列表。

**刷新不等于 Fetch。** 刷新只重读本地记录的提交和远端跟踪分支。看到「已同步」只表示两边已知的提交一致，不能证明服务器没有新提交，也不表示工作区没有改动。需要了解服务器最新状态时，再对相应仓库执行 Fetch。

| 看到的状态 | 如何判断 |
| --- | --- |
| 尚未读取 / 读取失败 | 等首轮完成，或检查仓库是否被移动、Git 是否可用。不要把未知状态当成同步。 |
| 无远端 / 未比较 | 先检查 `origin`。即使配置了远端，没有首个提交、处于分离 HEAD 或找不到对应分支时也不能比较。 |
| 本地领先 / 远端领先 | 数字表示一侧独有的提交数。展开行核对目录、分支和方向，再决定是否 Push 或 Pull。 |
| 已分叉 | 两边都有各自的提交。先看提交历史和未提交改动，不要把「分叉」当作普通落后。 |

自动刷新默认每 5 分钟一次，可在「常规设置」中关闭或改为 1–60 分钟。改完间隔要点「保存」。

## 读懂分叉

以 `backend-api` 为例，本地 `main` 比 `origin/main` 多 3 条提交，同时又少了对方的 2 条。**不能把 3 减 2，理解为本地只领先 1 条。** 两边各有对方没有的内容。

[![分叉示意：从同一祖先出发，本地 main 独有三条提交，远端跟踪分支 origin/main 独有两条提交](figures/diverged.svg)](figures/diverged.svg)

先核对仓库路径和比较分支，再看两边的提交历史与未提交改动。这里的 `origin/main` 是本机保存的远端跟踪分支，不是实时查询结果。

## 当前平台状态

| 平台和入口 | 从源码构建还需要什么 | CI 产物 |
| --- | --- | --- |
| Windows · [WinUI 3](../apps/windows/GitaView.Native/GitaView.Native.csproj) | .NET SDK 10、Windows SDK 10.0.26100 工具、Windows App SDK 构建支持 | Debug、x64、无签名 MSIX |
| Windows · [Flutter](../apps/flutter/README.md) | Flutter 桌面环境、Windows C++ 工具链；打包还需要 Windows SDK | Release、x64、无签名 MSIX |
| macOS · [Flutter](../apps/flutter/README.md) | Xcode、Flutter 的 macOS 构建环境。工程的部署目标为 macOS 12.0 | Debug 版 `gitaview.app`，不是已签名、公证的发行包 |

**Windows 安装前先看这里。** [WinUI 清单](../apps/windows/GitaView.Native/Package.appxmanifest)（0.1.5.27）和 [Flutter 清单](../apps/flutter/windows/msix/Package.appxmanifest)（0.2.0.0）都要求 Windows 11（最低 10.0.22000.0）。两者的包身份相同，打包安装后共用 `LocalState/data/settings.json`。只有 Flutter 提供别名编辑框，WinUI 能读取、显示并保留已有别名。

无签名 MSIX 只用于检查。安装需要有效签名。**不要用卸载旧包的方式切换版本**：WinUI 打包脚本的 `-Install` 会先移除同身份的已安装包，连同本地设置一起清除。操作前请备份设置，详见[签名与安装](native-architecture.md#签名与安装)。

旧 Tauri / React 客户端、桌面贴附实现和对应的发布流程已移除，旧版说明不适用于上面三种入口。

## 功能与边界

- 只管理 `origin`。优先比较当前分支跟踪的 `origin` 分支，否则尝试 `origin` 同名分支。Pull 和 Push 需要确认，执行前核心还会重新读取并校验。
- 主窗口与浮窗读取同一个引擎的状态；浮窗显示的关注列表最多 10 项，不受主窗口筛选影响。显式退出会停止扫描。
- 遇到「设置已被修改」，请重新加载后再编辑。提示「配置已恢复为默认值」时，先保留数据目录下的 `settings.corrupt-*` 原件。应用不会自动把损坏的文件当作新设置，也不会迁移旧 Tauri 设置。
- 双平台已做的实机检查与仍待验证的内容，见[按日期记录的验收结果](native-platform-acceptance.md)。

## 开发依赖

下文命令均从仓库根目录开始。共享核心需要 Git、Rust 1.95 或更高版本和 Cargo。想做格式与静态检查，还需要 rustfmt 和 Clippy。桌面构建工具只需按[平台要求](#当前平台状态)选择对应工具。

### 核对八仓示例

```bash
cargo test --locked -p gitaview-core --test contract_fixtures --test view_query
```

[契约测试](../crates/gitaview-core/tests/contract_fixtures.rs)核对样本的摘要和关注顺序，[视图测试](../crates/gitaview-core/tests/view_query.rs)核对排序、搜索和筛选。终端会显示测试结果，不会打开窗口，也不用把自己的仓库加进去。首次运行可能需要下载 Rust 依赖。

### 检查共享核心与 C ABI

```bash
cargo test --workspace --locked
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
```

### 构建 Windows WinUI 版

在 PowerShell 中逐条执行。上一条失败就停下，尤其不要用 `-SkipBuild` 打包旧目录。

```powershell
# Windows：打包布局检查、Rust 测试、真实 FFI 的 C# 测试
powershell -NoProfile -File scripts/native/test-windows.ps1

# Windows：构建 Release 自包含应用与打包布局
powershell -NoProfile -File scripts/native/build-windows.ps1 -Configuration Release

# Windows：生成无签名 MSIX 开发产物，不安装
powershell -NoProfile -File scripts/native/package-windows.ps1 -Configuration Release -SkipBuild
```

[Windows 解决方案](../apps/windows/GitaView.Native.slnx)的 Release 打包布局位于 `apps/windows/GitaView.Native/pkg/build/x64/Release/`。MSIX 输出到 `apps/windows/GitaView.Native/`。这些命令不会安装应用，详见[构建与检查](native-architecture.md#构建与检查)。

### 构建 Flutter 版

先核对 [pubspec.yaml](../apps/flutter/pubspec.yaml) 的 Dart SDK 要求（`^3.13.7`）。首次安装依赖会通过 Git 拉取 `desktop_multi_window`。按 [Flutter 宿主说明](../apps/flutter/README.md)选择 Windows 或 macOS 的命令：从仓库根目录构建 Rust 动态库，再到 `apps/flutter` 获取依赖、跑 Dart 测试和编译。

如果测试找不到动态库，先检查 `GV_FFI_LIB` 是否指向这次构建的文件。macOS 的 CI 还会把同一次构建的动态库复制到应用包的 `Contents/MacOS` 并逐字节比对。编译通过不代表已在真机验证窗口、菜单栏和浮窗。

## 契约验证

验证 JSON 样本时才需要 Python。CI 使用 Python 3.13，建议先激活独立虚拟环境。

```powershell
python -m pip install -r scripts/native/requirements-test.txt
python scripts/native/test-contract-schema.py
```

## 哪些改动会触发构建

[native-ci.yml](../.github/workflows/native-ci.yml) 检查分支推送和拉取请求，但只在改动命中指定路径时运行：根目录的 `Cargo.toml`、`Cargo.lock`，以及 `crates/`、`apps/windows/`、`apps/flutter/`、`contracts/`、`scripts/native/` 或工作流文件本身。只改根 README 或 `docs/` 不会触发它。

工作流分别验证两种 Windows 客户端、macOS 共享核心与 Dart 层、macOS Flutter Debug 编译。开发产物名为 `gitaview-native-windows-dev`、`gitaview-flutter-windows-dev`、`gitaview-flutter-macos-dev`。没有自动正式发布流程；推送 `v*` 标签不会生成或发布安装包。

## 品牌资源

应用图标由 `assets/brand/gitaview.svg` 生成，PNG / ICO 已随源码提交，正常构建不需要 Node.js。修改图标时才需要安装独立的资源工具：

```powershell
npm ci --prefix scripts/native
npm run generate --prefix scripts/native
```

Node.js / Sharp 仅用于资源生成，不参与原生 UI 或 Git 核心运行。

## 项目资料

- [产品原则](../PRODUCT.md)
- [当前架构、命令与签名说明](native-architecture.md)
- [双平台统一界面设计](native-app-ui-design.md)
- [平台工具链与验收范围](native-platform-matrix.md)
- [验收记录](native-platform-acceptance.md)
- [进度与历史实施记录](native-app-progress.md)
- [原生契约与测试数据](../contracts/native/v1/README.md)
