# 原生应用架构与构建

更新日期：2026-12-13。本文描述当前源码入口；原生改造的早期规划和审查记录用于查阅历史，不覆盖当前目录与命令。

## 当前结构

```text
Cargo.toml / Cargo.lock                 共享 Rust workspace
crates/gitaview-core/                   Git、设置、引擎、查询与 Summary 投影
crates/gitaview-ffi/                    C ABI、缓冲区与句柄生命周期
contracts/native/v1/                   JSON Schema、fixtures、期望值
apps/flutter/                           Flutter 宿主（0.2.0.0，含 windows/ 与 macos/）
apps/windows/GitaView.Native.slnx       Windows 解决方案（0.1.5.x WinUI 宿主）
apps/windows/GitaView.Native/           WinUI 3 主程序、设置、托盘与浮窗
apps/windows/GitaView.Native.Interop/   C ABI 包装
apps/windows/GitaView.Native.Contracts/ DTO 与契约 JSON 验证
apps/windows/GitaView.Native.Tests/     C# 契约与真实 FFI 测试
scripts/native/                        测试、构建、打包与资源生成
assets/brand/gitaview.svg               品牌矢量源
.github/workflows/native-ci.yml         唯一应用 CI
```

Windows 的 WinUI 和 Flutter 是两个客户端入口，共用 Rust 核心和 ABI v2。打包身份都是 `GitaView.Native`，设置位于包的 `LocalState/data/settings.json`。Flutter 的 macOS 工程在 `apps/flutter/macos`，由 Swift 插件接入菜单栏；不是独立的 `apps/macos` 工程。

## 沿着一次操作找代码

| 操作 | 入口和边界 |
| --- | --- |
| 添加或扫描目录 | [目录发现](../crates/gitaview-core/src/git/discovery.rs) 只返回候选。递归深度上限 8，预算 20 万条目、15 秒，在遍历点检查。遇到仓库停止下钻，跳过依赖缓存和目录符号链接。`truncated` 提醒调用方结果不完整；未截断也不意味着扫描了跳过的路径。 |
| 保存分组或别名 | [编辑规则](../crates/gitaview-core/src/settings/edit.rs) 核对版本，用 ID 索引构造候选；[设置服务](../crates/gitaview-core/src/settings.rs) 串行校验和写入；[文件存储](../crates/gitaview-core/src/storage/store.rs) 在同一目录暂存、刷盘并替换。写入失败不提交新版本。 |
| 等待刷新 | [引擎](../crates/gitaview-core/src/engine.rs) 维护配置镜像和扫描请求。配置变化会丢弃旧轮次结果并重扫；全局失败保留历史行，按当前配置投影。单个仓库失败只标该行。 |
| 展示列表或浮窗 | [查询](../crates/gitaview-core/src/view.rs) 计算分组、状态、搜索和行顺序；[摘要](../crates/gitaview-core/src/summary.rs) 遍历全量记录，仅输出计数和最多十条关注行。浮窗没有单独的扫描器，不需要看到路径和完整 URL。 |

分组列表是完整替换，`repoGroups` 和 `repoAliases` 则只覆盖列出的仓库。比如删掉一个分组，没写进 `repoGroups` 的成员也会解除归属，但别名保留。重复赋值按顺序处理，任一非法别名都会拒绝整次编辑。没有实际变化时不改设置文件或设置版本，不能据此推断刷新请求号也不变。

同一会话内，`stateRevision` 负责通知，`generation` 计已发布的扫描，`settingsRevision` 负责设置冲突检测。UI 不能把三个值互换。主列表按关系、原始名称的小写形式和 ID 排序；浮窗同档按显示名和 ID 排序，显示名优先用别名。

Git 子进程使用固定参数、进程树约束和超时。只有用户触发的网络操作才会与远端交互；定时扫描不执行 Fetch。日志写入有界队列并脱敏，分享前仍应核对内容。

## 构建与检查

共享核心：`cargo test --workspace --locked`、`cargo fmt --all -- --check`、`cargo clippy --workspace --all-targets --locked -- -D warnings`。

Windows 全套检查：`powershell -NoProfile -File scripts/native/test-windows.ps1`，包括 12 项打包布局检查、Rust workspace 测试和真实 FFI 的 C# 测试。测试数量随新增回归变化，以本次命令输出为准。

构建：`powershell -NoProfile -File scripts/native/build-windows.ps1 -Configuration Release`。脚本按配置构建 Rust FFI，发布自包含 WinUI 应用，并根据官方 build recipe 组装打包布局。Debug / Release 分别使用 `target/debug` / `target/release` 的 Rust DLL。布局检查验证 DLL 哈希和必需的 .NET 运行时文件。

打包：`powershell -NoProfile -File scripts/native/package-windows.ps1 -Configuration Release -SkipBuild`。输出 `apps/windows/GitaView.Native/GitaView.Native_<清单版本>_x64.msix`。默认无签名，不安装、不启动应用。

Flutter：按[宿主说明](../apps/flutter/README.md)先从仓库根构建 Rust 动态库，再到 `apps/flutter` 执行 Dart 测试和平台构建。Windows 打包脚本从仓库根调用，默认会在 Flutter 项目目录执行 Release 构建；已经构建时才加 `-SkipBuild`。macOS 的 Xcode target 叫 Runner，产品名为 `gitaview.app`。CI 检查可执行文件、复制动态库并逐字节比对，不能替代 GUI、签名和实机测试。

契约检查：先安装 `scripts/native/requirements-test.txt`，再执行 `python scripts/native/test-contract-schema.py`。Python 只用于开发验证，不嵌入应用。

## 签名与安装

需要签名时，设置 `GITAVIEW_SIGN_THUMBPRINT`，再给打包命令增加 `-Sign`。证书必须在本机证书存储中可用，且与包清单 Publisher 一致。脚本调用 Windows SDK 的 `signtool`；不得提交私钥、证书口令或本机发布配置。

仅 WinUI 的 `package-windows.ps1` 支持 `-Install`，还要求 `-Sign`。该选项会移除已安装的同身份包及其 LocalState，再安装新包。它不是普通构建步骤，仅在用户要求安装时使用。当前没有自动正式发布工作流，`v*` 标签不会触发安装包发布。

## 资源生成

普通构建使用已提交的图标，不需要 npm。修改品牌 SVG 时运行：

```powershell
npm ci --prefix scripts/native
npm run generate --prefix scripts/native
```

此目录的 npm 包只包含 Sharp 资源工具。根目录不再有 React / TypeScript / Vite 工程。

## 历史资料

旧客户端和仅适用于旧客户端的规格、CI、签名脚本及设计稿已从当前树移除。需要追溯时查看清理前提交 `64462c5`。原生实施和审查文档仍保留早期决策与证据；其中“保留旧工程”“提取旧源码”及旧路径只描述当时的工作，不要求恢复这些文件。
