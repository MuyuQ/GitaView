# GitaView

GitaView 把多个 Git 仓库的分支和提交差异放进一个桌面窗口。看一眼浮窗，就知道哪些仓库读取失败、哪些分支已经分叉。

[使用指南](docs/guide.md) · [平台与构建](docs/guide.md#当前平台状态) · [项目架构](docs/native-architecture.md)

## 八个仓库，先看哪几个？

[![八仓样本的关注列表：ci-runner 读取失败，backend-api 本地独有 3 条提交，远端独有 2 条，docs-site 远端领先 2 条，mobile-app 本地领先 4 条](docs/figures/attention.svg)](docs/figures/attention.svg)

图中是[八仓样本](contracts/native/v1/fixtures/snapshot-mixed-8.json)的关注列表示意，另有两个仓库已同步、两个未比较。

**为什么先看 `backend-api`，而不是领先 4 条的 `mobile-app`？** 前者本地独有 3 条提交，远端独有 2 条。[两边已经分叉](docs/figures/diverged.svg)，不能相减算成「领先 1 条」。

- **找仓库**：按组筛选，按别名、路径或分支搜索，区分同名项目。
- **看变化**：自动刷新只读本地记录。要核对服务器上的最新提交，主动 Fetch 即可。
- **同步前确认**：只管理 `origin`，Pull 和 Push 都需要确认，执行前会再次核对状态。

提供 Windows 11 和 macOS 桌面端源码，调用本机 Git，无需安装 `gita`。CI 产物仅供验证。Windows 两个安装包共用设置，[卸载前请先备份](docs/native-architecture.md#签名与安装)。

[平台验收记录](docs/native-platform-acceptance.md) · [开发与测试](docs/guide.md#开发依赖) · [MIT](LICENSE)
