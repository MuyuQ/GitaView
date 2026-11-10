// 托盘浮窗第二窗口（子 isolate 入口）。
//
// desktop_multi_window 为每个子窗口启动独立 Flutter 引擎，重新执行 main：
// args 固定为 `["multi_window", windowId, argumentsString]`（插件源码约定）。
// 本文件只在子窗口 isolate 内运行：
// - 主窗口经 DesktopMultiWindow.invokeMethod(windowId, 'summary', json)
//   推送 SummarySnapshot，这里严格解码后驱动 FlyoutWindowContent；
// - 三个动作（打开 / 刷新 / 退出）回传主窗口 isolate 决定（windowId 0）；
// - 失焦自动隐藏（C# TrayFlyoutWindow Deactivated → Dismiss），Esc 同语义；
//   系统关闭请求一律转为隐藏（子窗口不退出进程）；
// - 每次内容变化后自量内容高度并回传宿主（flyoutMeasured）；窗口定位
//   与尺寸只在宿主一处做（首帧估算高占位，实测回传后按真实高度重算，
//   底边贴托盘图标）——子窗口不再自行 setFrame。
library;

import 'dart:async';
import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../contracts/contracts.dart';
import '../ui/flyout_window.dart';

SummarySnapshot? _decodeSummary(String? json) {
  if (json == null || json.isEmpty) return null;
  try {
    return SummarySnapshot.decode(jsonDecode(json), 'flyout');
  } on ContractException {
    // 自家推送不应失败；防御性忽略畸形数据，保留上一份内容。
    return null;
  }
}

/// 子窗口入口：`main(List<String> args)` 检测到 multi_window 后调用。
Future<void> runFlyoutApp(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final windowId = int.parse(args[1]);
  final summary = ValueNotifier<SummarySnapshot?>(
      _decodeSummary(args.length > 2 && args[2].isNotEmpty ? args[2] : null));

  DesktopMultiWindow.setMethodHandler((call, fromWindowId) async {
    if (call.method == 'summary') {
      summary.value = _decodeSummary(call.arguments as String?);
    }
    return null;
  });

  Future<void> sendAction(String action) async {
    await DesktopMultiWindow.invokeMethod(0, 'flyoutAction', {'action': action});
  }

  final controller = WindowController.fromWindowId(windowId);
  // 系统关闭 / 失焦都转为隐藏，浮窗引擎常驻（对应 C# 子窗口生命周期）。
  await controller.setPreventClose(true);
  DesktopMultiWindow.addListener(_FlyoutWindowListener(controller));

  runApp(_FlyoutApp(
    windowId: windowId,
    summary: summary,
    onOpen: () => sendAction('open'),
    onRefresh: () => sendAction('refresh'),
    onExit: () => sendAction('exit'),
  ));
}

class _FlyoutWindowListener extends MultiWindowListener {
  final WindowController controller;

  _FlyoutWindowListener(this.controller);

  @override
  void onWindowBlur() {
    // 失焦即收起（C# Deactivated）；托盘左键再次点击由主窗口切换。
    unawaited(controller.hide());
  }

  @override
  void onWindowClose() {
    unawaited(controller.hide());
  }
}

class _FlyoutApp extends StatelessWidget {
  final int windowId;
  final ValueNotifier<SummarySnapshot?> summary;
  final Future<void> Function() onOpen;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onExit;

  const _FlyoutApp({
    required this.windowId,
    required this.summary,
    required this.onOpen,
    required this.onRefresh,
    required this.onExit,
  });

  @override
  Widget build(BuildContext context) {
    return FluentApp(
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: FluentThemeData(brightness: Brightness.light),
      darkTheme: FluentThemeData(brightness: Brightness.dark),
      home: _FlyoutScaffold(
        windowId: windowId,
        summary: summary,
        onOpen: onOpen,
        onRefresh: onRefresh,
        onExit: onExit,
      ),
    );
  }
}

class _FlyoutScaffold extends StatefulWidget {
  final int windowId;
  final ValueNotifier<SummarySnapshot?> summary;
  final Future<void> Function() onOpen;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onExit;

  const _FlyoutScaffold({
    required this.windowId,
    required this.summary,
    required this.onOpen,
    required this.onRefresh,
    required this.onExit,
  });

  @override
  State<_FlyoutScaffold> createState() => _FlyoutScaffoldState();
}

class _FlyoutScaffoldState extends State<_FlyoutScaffold> {
  // 最近一次内容自然尺寸（_MeasureSize 在布局期回调，这里只存值）。
  Size? _contentSize;
  // 每次快照变化都要向宿主重报一次：宿主 show() 会把窗口重置回估算高，
  // 内容尺寸没变时 _MeasureSize 不会再回调，复开的浮窗会停在估算高上
  // （底边一段空白）。
  bool _needReport = true;
  bool _reportScheduled = false;

  @override
  Widget build(BuildContext context) {
    // Esc = Dismiss（C# TrayFlyoutWindow Escape 键语义）。
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          unawaited(WindowController.fromWindowId(widget.windowId).hide());
        },
      },
      child: Focus(
        autofocus: true,
        child: ValueListenableBuilder<SummarySnapshot?>(
          valueListenable: widget.summary,
          builder: (context, summary, _) {
            _requestReport();
            // 测量必须与窗口约束解耦：Navigator 页给的是撑满窗口的紧约束，
            // 受界测量在「窗口偏矮的布局帧」（如子窗口首帧早于宿主定位，落
            // 在 fork 默认尺寸）会把钳制后的窗口高度当成内容高度上报，宿主
            // 照报定窗后窗口高度不再变化，浮窗被永久钉矮（Release 实机复
            // 现：正文与按钮行被裁且不再恢复）。OverflowBox 给内容无界高
            // 度，Column.min 永远量到自然高度，钳制陷阱不再存在；窗口偏矮
            // 的瞬态直接画出界（clipBehavior 默认 none），下一帧宿主按实测
            // 自然高重定位收敛。
            return OverflowBox(
              alignment: Alignment.topCenter,
              minWidth: 0,
              maxWidth: double.infinity,
              minHeight: 0,
              maxHeight: double.infinity,
              child: _MeasureSize(
                onChange: _onContentSize,
                child: FlyoutWindowContent(
                  summary: summary,
                  onOpen: () => widget.onOpen(),
                  onRefresh: () => widget.onRefresh(),
                  onExit: () => widget.onExit(),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  void _onContentSize(Size size) {
    _contentSize = size;
    _requestReport();
  }

  void _requestReport() {
    _needReport = true;
    if (_reportScheduled) return;
    _reportScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _reportScheduled = false;
      unawaited(_reportHeight());
    });
  }

  /// 上报内容自然高度（逻辑 px）给宿主；换算与窗口定位只在宿主一处做。
  ///
  /// 旧实现在这里自行 setFrame 且保持顶边收缩——浮窗从托盘向上展开时，
  /// 底边被抬高空出「估算高 − 实际高」的一段，浮窗脱开托盘图标。
  Future<void> _reportHeight() async {
    if (!mounted || !_needReport) return;
    final logicalHeight = _contentSize?.height;
    if (logicalHeight == null || logicalHeight <= 0) {
      // 尺寸未就绪：保留待报标记，下一帧（_MeasureSize 回调或快照推送）再报。
      return;
    }
    _needReport = false;
    try {
      await DesktopMultiWindow.invokeMethod(
          0, 'flyoutMeasured', {'height': logicalHeight});
    } on Exception {
      // 宿主通道未就绪（极早期帧）：排定下一帧重试。
      _requestReport();
    }
  }
}

/// 子树尺寸变化监听（MeasureSize 模式）：布局后比较尺寸，变化即回调。
/// 回调发生在布局期，只做轻量状态记录与 postFrame 排定，不做通道 I/O。
class _MeasureSize extends SingleChildRenderObjectWidget {
  final ValueChanged<Size> onChange;

  const _MeasureSize({required this.onChange, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasureSize(onChange);

  @override
  void updateRenderObject(
      BuildContext context, covariant _RenderMeasureSize renderObject) {
    renderObject.onChange = onChange;
  }
}

class _RenderMeasureSize extends RenderProxyBox {
  _RenderMeasureSize(this.onChange);

  ValueChanged<Size> onChange;
  Size? _previous;

  @override
  void performLayout() {
    super.performLayout();
    if (_previous != size) {
      _previous = size;
      onChange(size);
    }
  }
}
