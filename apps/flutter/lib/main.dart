// 应用入口：窗口初始化、单实例、引擎装配、托盘 / 浮窗、主题与页面导航壳。
//
// 对应 C# 宿主：Program.cs / App.xaml.cs / MainWindow.xaml.cs。
// - 窗口 840×520（最小 640×400），沉浸式标题栏（C# ExtendsContentIntoTitleBar
//   + TitleBarStyle.hidden）；Windows 上背景用 mica（C# MicaBackdrop BaseAlt）；
// - 单实例（windows_single_instance）：第二实例的参数回传首实例后退出——
//   协议激活 / 二次启动都只导航已有实例，不创建第二个引擎；
// - 深链 gitaview-native://：冷启动请求缓存，就绪后经 ProtocolNavigation
//   派发（未知 / 已删 ID 回总列表）；热请求立即派发；
// - 托盘（gitaview/platform 通道）：Windows = gv_platform C++ 插件，
//   macOS = 菜单栏状态项（GvPlatformPlugin.swift）；两端左键开合浮窗、
//   右键菜单（打开主程序 / 刷新 / 退出）；托盘不可用时同回退"关闭 = 退出"；
// - 浮窗 = desktop_multi_window 第二窗口（flyout_app.dart 子 isolate）；
// - 关闭策略接线 MainWindowClosePolicy：托盘可用 = 隐藏驻留，否则优雅退出；
// - 页面用 IndexedStack 常驻组件树，等价 C# NavigationCacheMode=Required：
//   设置页返回状态页保留筛选、搜索与行选择上下文。
//
// window_manager 0.6 的 legacy 桥（windowManager / WindowOptions /
// WindowListener）是包文档明确支持的迁移路径，且 setPreventClose →
// onWindowClose 的否决语义与 C# AppWindow.Closing 一一对应；新 nativeapi
// Window 尚无等价的"拦截关闭"入口。等上游补齐后切换并移除本忽略标记。
library;

// ignore_for_file: deprecated_member_use

import 'dart:async' show StreamController, StreamSubscription, unawaited;
import 'dart:io' show Directory, File, Platform, Process, exit;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:file_selector/file_selector.dart' show getDirectoryPath;
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart' show MethodCall, PlatformException;
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:window_manager/legacy.dart' as wm;
import 'package:windows_single_instance/windows_single_instance.dart';

import 'app_controller.dart';
import 'engine/engine_gateway.dart';
import 'engine/engine_service.dart';
import 'flyout/flyout_app.dart';
import 'flyout/flyout_host.dart';
import 'platform/platform_channel.dart';
import 'presentation/main_window_close_policy.dart';
import 'presentation/protocol_navigation.dart';
import 'presentation/ui_preferences.dart';
import 'ui/main_page.dart';
import 'ui/settings_page.dart';
import 'ui/theme/tokens.dart';

/// 单实例管道名（Windows 命名管道）。
const String _singleInstancePipe = 'gitaview-native-single-instance';

/// 开机启动状态读不到时的文案（与 AppController 构造默认一致）。
const String _startupStateUnread = '无法读取开机启动状态，返回此页后重试。';

/// 从启动参数中提取 gitaview-native:// 深链（协议激活以参数形式传入）。
String? _deepLinkFromArgs(List<String> args) {
  for (final arg in args) {
    if (arg.startsWith('gitaview-native://')) return arg;
  }
  return null;
}

Future<void> main(List<String> args) async {
  // desktop_multi_window 子窗口：独立 Flutter 引擎重新执行 main。
  if (args.length >= 2 && args[0] == 'multi_window') {
    await runFlyoutApp(args);
    return;
  }
  WidgetsFlutterBinding.ensureInitialized();

  // —— 单实例（非 Windows 为 no-op）：第二实例参数转交后退出 ——
  final coldStartLink = _deepLinkFromArgs(args);
  final hotLinks = StreamController<String>();
  await WindowsSingleInstance.ensureSingleInstance(
    args,
    _singleInstancePipe,
    bringWindowToFront: true,
    onSecondWindow: (secondArgs) {
      final link = _deepLinkFromArgs(secondArgs);
      if (link != null && !hotLinks.isClosed) {
        hotLinks.add(link);
      }
    },
  );

  // —— 窗口 ——
  // Windows：沉浸式标题栏 + mica；macOS：保留系统标题栏（平台差异允许），
  // 仅设定与 Windows 一致的内容尺寸。开发测试在 macOS 前台可运行。
  if (Platform.isWindows || Platform.isMacOS) {
    await wm.windowManager.ensureInitialized();
    // macOS：不阻塞等待 ready 回调（legacy 桥在 macOS 上可能永不完成，
    // 卡住 main() 导致窗口与 VM service 均不出现）——runner 默认窗口自行
    // 显示，尺寸设置 fire-and-forget。
    if (Platform.isWindows) {
      await wm.windowManager.waitUntilReadyToShow(
        const wm.WindowOptions(
          size: Size(840, 520),
          minimumSize: Size(640, 400),
          titleBarStyle: wm.TitleBarStyle.hidden, // 沉浸式标题栏
        ),
        () async {
          await wm.windowManager.show();
          await wm.windowManager.focus();
        },
      );
    } else {
      unawaited((() async {
        // macOS 同样采用沉浸式标题栏（用户反馈）：系统标题条隐藏，红绿灯
        // 覆盖在内容上（窗口按钮保留），拖拽走页面工具栏的 DragToMoveArea。
        await wm.windowManager.setTitleBarStyle(wm.TitleBarStyle.hidden);
        // window_manager 会在初始化时隐藏窗口：macOS 上必须显式 show。
        await wm.windowManager.setSize(const Size(840, 520));
        await wm.windowManager.setMinimumSize(const Size(640, 400));
        await wm.windowManager.show();
        await wm.windowManager.focus();
      })());
    }
    if (Platform.isWindows) {
      await acrylic.Window.initialize();
      await _applyMica(
          SchedulerBinding.instance.platformDispatcher.platformBrightness);
    }
  }

  // —— 平台路径 ——
  // 打包身份下使用 LocalState（与 0.1.5.x 的 settings.json 同一份数据，
  // 原位升级不迁移）；未打包 / 非 Windows 退回本地目录占位。
  final platform = GvPlatformChannel();
  var dataDirectory = '';
  var logDirectory = '';
  if (Platform.isWindows) {
    try {
      final paths = await platform.systemPaths();
      dataDirectory = paths.dataDirectory;
      logDirectory = paths.logDirectory;
    } on PlatformException {
      // 通道未就绪（如插件注册失败）：回退默认目录，引擎创建仍走绝对路径。
      final fallback = _resolveAppDataRoot();
      dataDirectory = '${fallback.path}/data';
      logDirectory = '${fallback.path}/logs';
    }
  } else {
    final fallback = _resolveAppDataRoot();
    dataDirectory = '${fallback.path}/data';
    logDirectory = '${fallback.path}/logs';
  }

  // —— 引擎 ——
  final service = EngineService(
    dataDirectory: dataDirectory,
    logDirectory: logDirectory,
  );

  // 启动项状态（best-effort：注册表镜像；读不到时回退"无法读取"文案）。
  var startupText = '';
  if (Platform.isWindows) {
    try {
      startupText = startupTaskStateText(await platform.startupTaskState());
    } on PlatformException {
      startupText = startupTaskStateText(-1);
    }
  }

  // —— 界面偏好（宿主本地持久化；主题不入 settings.json 契约）——
  final uiPreferences =
      UiPreferences(Directory(_uiPreferencesRoot(dataDirectory)));
  final initialThemeMode = switch (await uiPreferences.loadThemeMode()) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  runApp(GitaViewApp(
    service: service,
    platform: platform,
    coldStartLink: coldStartLink,
    hotLinks: hotLinks.stream,
    startupStateText: startupText,
    uiPreferences: uiPreferences,
    initialThemeMode: initialThemeMode,
  ));
}

/// 界面偏好文件所在根：数据目录（`<root>/data`）的上一级。
String _uiPreferencesRoot(String dataDirectory) => dataDirectory.isEmpty
    ? _resolveAppDataRoot().path
    : File(dataDirectory).parent.path;

/// 非 Windows 开发环境的数据根（保证绝对路径且可写）。
Directory _resolveAppDataRoot() {
  final localAppData = Platform.environment['LOCALAPPDATA'];
  if (localAppData != null && localAppData.isNotEmpty) {
    return Directory('$localAppData/GitaView');
  }
  return Directory('${Directory.systemTemp.path}/gitaview-appdata');
}

/// Windows mica 背景；主题明暗变化时由 [GitaViewAppState] 更新。
Future<void> _applyMica(Brightness brightness) async {
  await acrylic.Window.setEffect(
    effect: acrylic.WindowEffect.mica,
    dark: brightness == Brightness.dark,
  );
}

class GitaViewApp extends StatefulWidget {
  final EngineService service;
  final GvPlatformChannel platform;
  final String? coldStartLink;
  final Stream<String> hotLinks;
  final String startupStateText;

  /// 宿主本地 UI 偏好（主题持久化；不入 settings.json 契约）。
  final UiPreferences uiPreferences;
  final ThemeMode initialThemeMode;

  const GitaViewApp({
    super.key,
    required this.service,
    required this.platform,
    required this.coldStartLink,
    required this.hotLinks,
    required this.startupStateText,
    required this.uiPreferences,
    required this.initialThemeMode,
  });

  @override
  State<GitaViewApp> createState() => _GitaViewAppState();
}

class _GitaViewAppState extends State<GitaViewApp>
    with WidgetsBindingObserver {
  late final AppController controller = AppController(
    gateway: EngineServiceGateway(widget.service),
    engineEvents: widget.service,
    launchTarget: Platform.isWindows
        ? (kind, value) => widget.platform.openTarget(kind: kind, value: value)
        : Platform.isMacOS
            // macOS 开发构建：系统 open 打开目录 / URL（无 shell 拼接）。
            ? (kind, value) => Process.run('open', [value])
                .then((result) => result.exitCode == 0)
                .catchError((_) => false)
            : null,
    pickFolder: Platform.isWindows
        ? (title) => widget.platform.pickFolder(title)
        : Platform.isMacOS
            // file_selector 在 macOS 走系统目录选择器。
            ? (title) => getDirectoryPath()
            : null,
    startupStateText: widget.startupStateText.isEmpty
        ? _startupStateUnread
        : widget.startupStateText,
  );

  /// 页面索引：0 = 状态明细，1 = 设置（托盘菜单 / 深链也可切换）。
  final ValueNotifier<int> pageIndex = ValueNotifier<int>(0);

  /// 主题模式（设置页「外观」切换；宿主本地持久化）。
  ThemeMode get themeMode => _themeMode;

  late ThemeMode _themeMode = widget.initialThemeMode;

  /// 切换主题并持久化；Windows 下 mica 背景跟随生效后的明暗。
  Future<void> setThemeMode(ThemeMode mode) async {
    if (_themeMode == mode) return;
    setState(() => _themeMode = mode);
    await widget.uiPreferences.saveThemeMode(
        switch (mode) {
          ThemeMode.light => 'light',
          ThemeMode.dark => 'dark',
          ThemeMode.system => 'system',
        },
    );
    if (Platform.isWindows) {
      unawaited(_applyMica(
          mode == ThemeMode.system
              ? SchedulerBinding
                  .instance.platformDispatcher.platformBrightness
              : (mode == ThemeMode.dark ? Brightness.dark : Brightness.light),
      ));
    }
  }

  late final FlyoutWindowHost flyout = FlyoutWindowHost(
    // 子窗口创建后由宿主插件做浮窗形态收尾：macOS 隐藏标题栏按钮簇并
    // 置顶；Windows 禁用 DWM 显隐过渡（否则收起时面板溶成半透明虚影）。
    onWindowCreated:
        (Platform.isMacOS || Platform.isWindows)
            ? widget.platform.styleFlyoutWindow
            : null,
  );
  final ProtocolNavigation _protocol = ProtocolNavigation();
  bool _exitRequested = false;
  bool _trayAvailable = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 浮窗推送跟随与深链就绪与平台无关；Windows 专属通道见下方分支。
    widget.service.addListener(_onServiceChanged);
    if (Platform.isWindows || Platform.isMacOS) {
      // 先拦截系统关闭，交给 MainWindowClosePolicy 决定隐藏还是退出
      // （对应 C# AppWindow.Closing → HandleMainWindowClose；macOS 托盘
      // 驻留时红绿灯关闭同样隐藏，不可用时策略转优雅退出）。
      wm.windowManager.setPreventClose(true).then((_) {
        wm.windowManager.addListener(_CloseInterceptor(this));
      });
      // 引擎启动 + 托盘 + 深链就绪（对应 C# App.OnLaunched 序列）。
      unawaited(_bootstrap());
      // 子窗口回传（打开 / 刷新 / 退出动作 + 实测内容高度），两端共用
      // 同一浮窗链路。
      DesktopMultiWindow.setMethodHandler(_onFlyoutMessage);
    } else {
      // 其余平台（Linux 开发）同样启动引擎（共享核心在 macOS CI 有覆盖）。
      unawaited(widget.service.start().then((_) {
        return controller.requery();
      }).then((_) => _registerProtocolReady()));
    }
    // 深链：冷启动请求缓存，首份快照就绪后派发（setReady 在 _bootstrap /
    // 首次快照时注册，见 _registerProtocolReady）；热请求立即派发。
    if (widget.coldStartLink != null) {
      _protocol.request(widget.coldStartLink);
    }
    // 热链接流本身与页面同生命周期；dispose 时一并取消。
    _hotLinkSubscription = widget.hotLinks.listen(_protocol.request);
  }

  StreamSubscription<String>? _hotLinkSubscription;
  bool _protocolReady = false;

  /// 深链就绪：注册存在性查询与导航执行（引擎启动且首份快照可用之后；
  /// 过早注册会把冷启动请求立即降级为总列表——C# 在 OnLaunched 末尾注册）。
  void _registerProtocolReady() {
    if (_protocolReady) return;
    // 快照未就绪不注册：存在性探测会读到 null 并把冷启动深链降级。
    if (widget.service.snapshot == null) return;
    _protocolReady = true;
    _protocol.setReady(
      (repoId) =>
          widget.service.snapshot?.repos.any((repo) => repo.id == repoId) ??
          false,
      (route) {
        pageIndex.value = 0;
        unawaited(controller.navigateFromProtocol(route.repoId));
      },
    );
  }

  Future<void> _bootstrap() async {
    await widget.service.start();
    await controller.requery();
    _registerProtocolReady();
    // 托盘注册（Windows = gv_platform，macOS = 菜单栏状态项）：失败则回退
    // "关闭 = 退出"（C# 托盘创建失败同样回退）。点击语义两端一致：左键
    // onTrayLeftClick 开合浮窗，右键系统菜单。Exception 而非仅
    // PlatformException：通道无 handler 时 invokeMethod 抛 MissingPluginException。
    try {
      _trayAvailable = await widget.platform.ensureTray();
    } on Exception {
      _trayAvailable = false;
    }
    if (_trayAvailable) {
      widget.platform.setHandlers(
        onTrayLeftClick: _toggleFlyout,
        onTrayMenuAction: _onTrayMenuAction,
      );
      // 浮窗预创建：第二引擎冷启动 1-3 秒，启动后延迟 2 秒在后台完成，
      // 首次托盘点击即开即显。失败无碍——首次点击仍走完整创建流程。
      unawaited(_preloadFlyout());
    }
  }

  /// 后台预创建浮窗子窗口（不显示）。
  Future<void> _preloadFlyout() async {
    await Future<void>.delayed(const Duration(seconds: 2));
    try {
      await flyout.preload(summary: widget.service.summary);
    } on Exception {
      // 预创建失败不阻断功能。
    }
  }

  /// 托盘左键：显示 / 收起浮窗（定位到托盘图标，C# TrayWindow 点击语义）。
  Future<void> _toggleFlyout() async {
    final context = widget.platform.trayContext();
    try {
      await flyout.toggle(tray: await context, summary: widget.service.summary);
    } on Exception {
      // 托盘上下文短暂不可读 / 子窗口通道异常（createWindow 失败抛
      // MissingPluginException 等）：忽略本次点击。
    }
  }

  /// 托盘右键菜单（1=打开主程序 2=刷新 3=退出，与 C# TrayWindow 一致）。
  Future<void> _onTrayMenuAction(int action) async {
    switch (action) {
      case 1:
        await _showMainWindow();
      case 2:
        await controller.refresh();
        // C# RefreshFromTrayAsync：托盘刷新完成后主窗口可见。
        await _showMainWindow();
      case 3:
        await _requestExit();
    }
  }

  /// 子窗口 isolate 经 DesktopMultiWindow 的回传：动作（打开 / 刷新 /
  /// 退出）与实测内容高度（宿主按真实高度重算浮窗定位）。
  Future<Object?> _onFlyoutMessage(MethodCall call, int fromWindowId) async {
    if (call.method == 'flyoutMeasured') {
      final args = call.arguments;
      final height = args is Map ? args['height'] : null;
      if (height is num) {
        await flyout.onMeasured(height.toDouble());
      }
      return null;
    }
    if (call.method != 'flyoutAction') return null;
    final args = call.arguments;
    final action = args is Map ? args['action'] as String? : null;
    switch (action) {
      case 'open':
        await flyout.hide();
        await _showMainWindow();
      case 'refresh':
        await controller.refresh();
      case 'exit':
        await _requestExit();
    }
    return null;
  }

  Future<void> _showMainWindow() async {
    if (Platform.isWindows || Platform.isMacOS) {
      await wm.windowManager.show();
      await wm.windowManager.focus();
    }
    pageIndex.value = 0;
  }

  void _onServiceChanged() {
    if (widget.service.snapshot != null) {
      _registerProtocolReady();
    }
    if (flyout.isVisible) {
      unawaited(flyout.push(widget.service.summary));
    }
  }

  @override
  void didChangePlatformBrightness() {
    super.didChangePlatformBrightness();
    if (Platform.isWindows) {
      unawaited(_applyMica(
          SchedulerBinding.instance.platformDispatcher.platformBrightness));
    }
  }

  /// 优雅退出：移除托盘与浮窗 → 停止引擎 → 结束进程（C# App.RequestExit 序列）。
  Future<void> _requestExit() async {
    if (_exitRequested) return;
    _exitRequested = true;
    if (Platform.isWindows || Platform.isMacOS) {
      unawaited(widget.platform.removeTray());
      await flyout.dispose();
      DesktopMultiWindow.setMethodHandler(null);
    }
    await _hotLinkSubscription?.cancel();
    await widget.service.requestExit();
    if (Platform.isWindows) {
      await wm.windowManager.destroy();
    } else if (Platform.isMacOS) {
      // 引擎已优雅停止、托盘已移除；macOS 无"关窗即退出"语义，直接收尾。
      exit(0);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.service.removeListener(_onServiceChanged);
    _hotLinkSubscription?.cancel();
    pageIndex.dispose();
    controller.dispose();
    widget.service.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FluentApp(
      title: 'GitaView',
      themeMode: themeMode,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      home: _HomeShell(state: this),
    );
  }
}

/// 关闭拦截：window_manager 的 onWindowClose → 关闭策略（C# AppWindow.Closing）。
class _CloseInterceptor with wm.WindowListener {
  final _GitaViewAppState _state;

  _CloseInterceptor(this._state);

  @override
  void onWindowClose() {
    // 托盘可用 = 关闭隐藏驻留；否则优雅退出（C# MainWindowClosePolicy）。
    MainWindowClosePolicy.handle(
      exitRequested: _state._exitRequested,
      trayAvailable: _state._trayAvailable,
      hide: () => unawaited(wm.windowManager.hide()),
      requestExit: () => unawaited(_state._requestExit()),
    );
  }
}

/// 主题：token 表映射为 FluentThemeData（浅 / 深同一套语义角色）。
FluentThemeData _buildTheme(Brightness brightness) {
  final colors = brightness == Brightness.dark ? gvDarkColors : gvLightColors;
  final base = brightness == Brightness.dark
      ? Typography.fromBrightness(brightness: Brightness.dark)
      : Typography.fromBrightness(brightness: Brightness.light);
  TextStyle withUiFont(TextStyle style) => style.copyWith(
        fontFamily: GvFonts.ui,
        fontFamilyFallback: GvFonts.uiFallback,
      );
  return FluentThemeData(
    brightness: brightness,
    scaffoldBackgroundColor:
        Platform.isWindows ? const Color(0x00000000) : colors.surface,
    typography: Typography.raw(
      display: withUiFont(base.display!),
      titleLarge: withUiFont(base.titleLarge!),
      title: withUiFont(base.title!),
      subtitle: withUiFont(base.subtitle!),
      bodyLarge: withUiFont(base.bodyLarge!),
      bodyStrong: withUiFont(base.bodyStrong!),
      body: withUiFont(base.body!),
      caption: withUiFont(base.caption!),
    ),
  );
}

/// 主页壳：引擎状态分支 + 页面切换（IndexedStack 保留上下文）。
class _HomeShell extends StatelessWidget {
  final _GitaViewAppState state;

  const _HomeShell({required this.state});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([state.widget.service, state.controller]),
      builder: (context, _) {
        final service = state.widget.service;
        switch (service.state) {
          case EngineServiceState.idle:
          case EngineServiceState.starting:
            return const ScaffoldPage(
              content: Center(child: ProgressRing()),
            );
          case EngineServiceState.failed:
            // 启动失败页（C# App：错误弹窗 + 退出；此处提供重试入口）。
            return ScaffoldPage(
              content: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'GitaView 启动失败：\n${service.startupError ?? ''}\n\n'
                        '请确认 gitaview_ffi.dll 与数据目录可用后重试。',
                        style: GvTextStyles.body(gvColorsOf(context).ink),
                      ),
                      const SizedBox(height: GvSpacing.content),
                      Button(
                        onPressed: () {
                          state.widget.service.start();
                        },
                        child: Text('重试',
                            style: GvTextStyles.body(gvColorsOf(context).ink)),
                      ),
                    ],
                  ),
                ),
              ),
            );
          case EngineServiceState.running:
          case EngineServiceState.stopping:
          case EngineServiceState.stopped:
            return _PageHost(state: state);
        }
      },
    );
  }
}

/// 页面宿主：状态页 / 设置页常驻（返回保留上下文）。
class _PageHost extends StatefulWidget {
  final _GitaViewAppState state;

  const _PageHost({required this.state});

  @override
  State<_PageHost> createState() => _PageHostState();
}

class _PageHostState extends State<_PageHost> {
  @override
  Widget build(BuildContext context) {
    final controller = widget.state.controller;
    return ValueListenableBuilder<int>(
      valueListenable: widget.state.pageIndex,
      builder: (context, index, _) {
        return IndexedStack(
          index: index,
          children: [
            MainPage(
              controller: controller,
              onOpenSettings: () => widget.state.pageIndex.value = 1,
              dragToolbar: Platform.isWindows || Platform.isMacOS,
              captionBar: Platform.isWindows
                  ? wm.WindowCaption(
                      brightness: FluentTheme.of(context).brightness,
                      backgroundColor: const Color(0x00000000),
                    )
                  : null,
            ),
            SettingsPage(
              controller: controller,
              onBack: () => widget.state.pageIndex.value = 0,
              themeMode: widget.state.themeMode,
              onThemeModeChanged: widget.state.setThemeMode,
            ),
          ],
        );
      },
    );
  }
}
