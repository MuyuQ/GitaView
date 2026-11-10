// 托盘浮窗宿主（主窗口 isolate 侧）：第二窗口的创建、定位、数据推送。
//
// 对应 C# TrayWindow / TrayFlyoutWindow 协作：
// - 左键托盘 → toggle（可见即收起，不可见即按 TrayFlyoutPresentation.position
//   锚定到托盘图标后显示）；
// - 快照推送 → DesktopMultiWindow.invokeMethod(flyoutId, 'summary', json)，
//   子窗口严格解码（见 flyout_app.dart）；
// - 子窗口动作回调（flyoutAction）与实测高度回传（flyoutMeasured）由
//   main.dart 的通道分发处理；
// - 窗口尺寸 400 逻辑宽 × 估算高（仅首帧占位），底边在托盘上方（gap/翻转
//   到下方的规则在 TrayFlyoutPresentation.position）；子窗口实测内容高度
//   回传后由 [onMeasured] 按真实高度重算定位，底边（上开）/ 顶边（下翻）
//   继续贴锚点，估算误差不产生悬空缝隙。
//
// 坐标单位：定位纯逻辑输出物理像素；Windows 窗口 API 同单位原样使用，
// macOS 的 desktop_multi_window fork setFrame/getFrame 以左上原点逻辑点
// 为单位，经 TrayFlyoutPresentation.nativeFrame 除以缩放换算。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:ui' show Rect;

import 'package:desktop_multi_window/desktop_multi_window.dart';

import '../contracts/contracts.dart';
import '../platform/platform_channel.dart' show TrayContext;
import '../presentation/tray_flyout_presentation.dart';

/// 估算逻辑高度：头部 + 摘要 + 关注列表若干行 + 按钮行。
/// 仅子窗口实测高度回传前的首帧定位占位（onMeasured 随即重算）。
const double kFlyoutEstimatedLogicalHeight = 420;

final class FlyoutWindowHost {
  FlyoutWindowHost({this.onWindowCreated});

  /// 子窗口首次创建后的宿主侧收尾（styleFlyoutWindow：macOS 调浮窗形态；
  /// Windows 禁用 DWM 显隐过渡，浮窗重建后的新窗口需要重新设置）。
  final Future<void> Function()? onWindowCreated;

  WindowController? _window;
  TrayContext? _tray;
  bool _visible = false;
  bool _styled = false;
  bool _firstShowChecked = false;

  bool get isVisible => _visible;

  /// 预创建浮窗子窗口（不显示）：引擎冷启动 1-3 秒，应用启动时后台完成，
  /// 首次托盘点击免去冷启动、即开即显。已存在时为空操作。
  Future<void> preload({required SummarySnapshot? summary}) async {
    await _ensureWindow(summary: summary);
  }

  /// 托盘左键：显示 / 收起浮窗。
  Future<void> toggle({
    required TrayContext tray,
    required SummarySnapshot? summary,
  }) async {
    // 以子窗口真实可见状态为准：子窗口失焦会自藏（flyout_app 监听 blur），
    // 本地 _visible 缓存随之过时——若按缓存 toggle，下一次点击会走 hide
    // 分支导致浮窗"打不开"（Windows / macOS 同款竞态）。
    final bool hidden = _window == null || await _window!.isHidden();
    if (!hidden) {
      await hide();
      return;
    }
    await show(tray: tray, summary: summary);
  }

  /// 创建浮窗子窗口（已存在时为空操作）。创建即完成引擎冷启动与形态
  /// 收尾，窗口保持隐藏；定位与显示由 [show] 负责。
  Future<void> _ensureWindow({required SummarySnapshot? summary}) async {
    if (_window != null) return;
    _window = await DesktopMultiWindow.createWindow(
        summary == null ? '' : jsonEncode(summary.toJson()));
    if (Platform.isMacOS) {
      // 浮窗形态收尾仅 macOS 需要：fork 的 resizable/setMovable 是 macOS
      // 专属方法（Windows 侧回 NotImplemented）。
      await _window!.resizable(false);
      await _window!.setMovable(false);
    } else if (Platform.isWindows) {
      // fork 在 Windows 用 WS_OVERLAPPEDWINDOW 创建子窗口——带标准标题栏
      // （最小化/最大化/关闭），托盘弹出窗不该有这些。showTitleBar(false)
      // 走 fork 的 WM_NCCALCSIZE 隐藏分支去除系统边框（RustDesk 式无边框）；
      // 关闭走浮窗内「退出」，隐藏走失焦与托盘开合。
      await _window!.showTitleBar(false);
      // 窗口已建、尚未 show：现在禁用 DWM 显隐过渡，连首次淡入一起抑制，
      // 收起/显示都是瞬时切换（styleFlyoutWindow 的 Windows 分支）。
      await onWindowCreated?.call();
    }
  }

  /// 按托盘上下文定位并显示（已存在则复用同一子窗口）。
  Future<void> show({
    required TrayContext tray,
    required SummarySnapshot? summary,
  }) async {
    await _ensureWindow(summary: summary);
    // 记住本次锚定上下文：子窗口实测高度回传时按同一显示器/缩放重算定位。
    _tray = tray;
    final scale = tray.scale;
    final width = TrayFlyoutPresentation.flyoutLogicalWidth * scale;
    await _applyFrame(
      tray: tray,
      widthPhysical: width.round(),
      heightPhysical: (kFlyoutEstimatedLogicalHeight * scale).round(),
    );
    await _window!.show();
    if (Platform.isMacOS && !_firstShowChecked) {
      // fork 的 FlutterWindowInner 覆写 order：每个子窗口首次 order 会被
      // hiddenSubWindowAtLaunch 强制隐藏一次（per-window 防启动闪烁旗标）。
      // 首 show 被吞掉时补一次——旗标 per-window 只命中一次，后续 show
      // 不再做 isHidden 往返。
      _firstShowChecked = true;
      if (await _window!.isHidden()) {
        await _window!.show();
      }
    }
    _visible = true;
    if (Platform.isMacOS && !_styled) {
      // 标题栏按钮簇在窗口首次上屏后才实例化——创建时 standardWindowButton
      // 链为空，隐藏无效；上屏后再收尾（仅一次，样式随窗口保持）。
      await onWindowCreated?.call();
      _styled = true;
    }
    await push(summary);
  }

  /// 子窗口实测内容高度（逻辑 px）回传：按真实高度重算定位。
  ///
  /// 首帧按 [kFlyoutEstimatedLogicalHeight] 占位，估算高与真实内容高的差
  /// 原本表现为浮窗底边悬空（旧实现子窗口保持顶边自行收缩，底边抬高恰好
  /// 这么多）。现在定位只在宿主一处：实测后用同一 anchoredFrame 重算——
  /// 上开时底边仍贴 `锚点顶 − gap`，下翻时顶边仍贴锚点底。
  Future<void> onMeasured(double logicalHeight) async {
    final tray = _tray;
    final window = _window;
    if (tray == null || window == null || !_visible) return;
    if (logicalHeight <= 0) return;
    await _applyFrame(
      tray: tray,
      widthPhysical:
          (TrayFlyoutPresentation.flyoutLogicalWidth * tray.scale).round(),
      // 向上取整：窗口物理高只多不少，避免亚像素舍入裁掉底部分隔线。
      heightPhysical: (logicalHeight * tray.scale).ceil(),
    );
  }

  Future<void> _applyFrame({
    required TrayContext tray,
    required int widthPhysical,
    required int heightPhysical,
  }) async {
    final frame = TrayFlyoutPresentation.anchoredFrame(
      workArea: tray.workArea,
      anchor: tray.icon,
      width: widthPhysical,
      height: heightPhysical,
      scale: tray.scale,
      logicalUnits: Platform.isMacOS,
    );
    await _window!
        .setFrame(Rect.fromLTWH(frame.x, frame.y, frame.width, frame.height));
  }

  /// 推送最新 Summary 快照到浮窗（未创建时静默跳过）。
  Future<void> push(SummarySnapshot? summary) async {
    final window = _window;
    if (window == null || !_visible) return;
    await DesktopMultiWindow.invokeMethod(
        window.windowId, 'summary', summary == null ? '' : jsonEncode(summary.toJson()));
  }

  Future<void> hide() async {
    final window = _window;
    if (window == null) return;
    await window.hide();
    _visible = false;
  }

  /// 退出序列：关闭子窗口（子窗口 setPreventClose(true) 把 close 转为 hide，
  /// 所以先解除拦截再关闭，避免引擎常驻泄漏）。
  Future<void> dispose() async {
    final window = _window;
    if (window == null) return;
    await window.setPreventClose(false);
    await window.close();
    _window = null;
    _tray = null;
    _visible = false;
  }
}
