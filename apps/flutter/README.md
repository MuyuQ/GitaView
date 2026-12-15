# GitaView Flutter 宿主

`apps/flutter` 是 Windows 与 macOS 共用的 Flutter 项目。下面每段命令都从**仓库根目录**开始。需要 Git、Rust 1.95+、Flutter 桌面工具链，以及满足 [pubspec.yaml](pubspec.yaml) 要求的 Dart SDK。首次获取依赖还会读取 `desktop_multi_window` 的 Git 依赖。

## Windows：Dart 测试与无签名 MSIX

```powershell
cargo build -p gitaview-ffi --release --locked
$env:GV_FFI_LIB = (Resolve-Path target/release/gitaview_ffi.dll).Path
Push-Location apps/flutter
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
flutter build windows --release
Pop-Location
powershell -NoProfile -File scripts/native/package-flutter-windows.ps1 -SkipBuild
```

逐条执行，出错先停下；如果已经切换目录，先用 `Pop-Location` 回到仓库根。测试用的 `GV_FFI_LIB` 只需在当前终端设置。构建需要 Windows 桌面 C++ 工具链，打包还需 Windows SDK。打包脚本未加 `-SkipBuild` 时会自行进入 Flutter 目录构建，输出 `apps/flutter/GitaView.Native_<版本>_x64.msix`。无签名产物用于检查，不直接安装。

两套 Windows 宿主共用包身份与 `LocalState/data/settings.json`。WinUI 可显示 Flutter 保存的别名，改分组时会保留别名，但没有别名编辑框。不要用删除同身份包来切换版本，否则可能丢失设置。

## macOS：Dart 测试与 Debug 编译

```bash
cargo build -p gitaview-ffi --release --locked
export GV_FFI_LIB="$PWD/target/release/libgitaview_ffi.dylib"
(
  cd apps/flutter &&
  flutter pub get &&
  flutter analyze --no-pub &&
  flutter test --no-pub &&
  flutter build macos --debug --no-pub
)
```

需要 Xcode 和 Flutter 的 macOS 构建环境。产物在 `apps/flutter/build/macos/Build/Products/Debug/gitaview.app`。CI 另将同一次构建的 dylib 复制到 `Contents/MacOS` 并校验内容。产品名来自 [AppInfo.xcconfig](macos/Runner/Configs/AppInfo.xcconfig)，改名时同步检查 [CI 的路径和可执行文件名](../../.github/workflows/native-ci.yml)。Debug 产物不等同于已签名、公证且可以分发的安装包。

## 定位问题

- 测试找不到动态库：先检查终端是否指向当前仓库构建的文件，位数和架构是否一致。不应拿另一套宿主的旧库冒充本次构建。
- 契约解码失败：对照 [v1 共享样本](../../contracts/native/v1/README.md)、`lib/contracts` 和 `lib/ffi`。ABI 版本是 2，JSON schema 版本是 1。
- 判断是数据还是显示问题：`lib/engine` 负责 isolate 间传递；`lib/app_controller.dart` 将快照投影为列表行；`lib/presentation` 管理交互规则，`lib/ui` 负责界面。托盘与菜单栏在 `windows/runner` 和 `macos/Runner`，浮窗复用主引擎的摘要。
