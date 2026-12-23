// The plugins behind DesktopWindow and LaunchAtStartup (tray.dart): window_manager and launch_at_startup.
// window_manager's 0.5 API is used, although it is deprecated: its native API does not find a Windows window that is not
// the active one, which is what the window is when the user goes on working while the app starts.
// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:window_manager/legacy.dart';

import 'tray.dart';

/// The app's own identifier: the bundle and application id on macOS and Linux, and the name of the login entry and of the
/// single-instance lock.
const desktopAppId = 'app.holebridge.holebridge';

/// The app window. From the first listener of [closeRequests] on, the close button no longer closes it.
class AppWindow with WindowListener implements DesktopWindow {
  AppWindow([WindowManager? plugin]) : _plugin = plugin ?? windowManager;

  final WindowManager _plugin;

  late final _closeRequests = StreamController<void>.broadcast(
    onListen: () {
      _plugin.addListener(this);
      unawaited(_plugin.setPreventClose(true));
    },
  );

  @override
  Stream<void> get closeRequests => _closeRequests.stream;

  @override
  void onWindowClose() => _closeRequests.add(null);

  @override
  Future<void> hide() => _plugin.hide();

  @override
  Future<void> show() async {
    await _plugin.show();
    await _plugin.focus();
  }

  @override
  Future<void> destroy() => _plugin.destroy();
}

/// Start at login: a login item on macOS 13 and later, an entry under the user's Run key on Windows, a file in the
/// autostart folder on Linux. A change that the system refuses shows in [isEnabled].
class LoginItem implements LaunchAtStartup {
  LoginItem([LaunchAtLogin? plugin]) : _given = plugin;

  final LaunchAtLogin? _given;

  /// Null where the system has no login items (macOS 12).
  late final LaunchAtLogin? _plugin =
      _given ??
      (LaunchAtLogin.isSupported() ? LaunchAtLogin.createWithIdAndDisplayName(desktopAppId, 'HoleBridge') : null);

  @override
  Future<bool> isEnabled() async => _plugin?.isEnabled ?? false;

  @override
  Future<void> enable() async => _plugin?.enable();

  @override
  Future<void> disable() async => _plugin?.disable();
}
