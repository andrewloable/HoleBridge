// The adapters over window_manager and launch_at_startup (lib/src/desktop/desktop.dart). The shell's tests fake
// DesktopWindow and LaunchAtStartup, so these are the only tests of what the adapters ask the plugins for.
// ignore_for_file: deprecated_member_use
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/desktop/desktop.dart';
import 'package:holebridge/src/desktop/tray.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:window_manager/legacy.dart';

import '../helpers/fake_engine_host.dart';

class _Plugin extends Fake implements WindowManager {
  final List<String> calls = [];
  WindowListener? listener;

  @override
  void addListener(WindowListener listener) => this.listener = listener;

  @override
  Future<void> setPreventClose(bool isPreventClose) async => calls.add('preventClose $isPreventClose');

  @override
  Future<void> show({bool inactive = false}) async => calls.add('show');

  @override
  Future<void> focus() async => calls.add('focus');

  @override
  Future<void> hide() async => calls.add('hide');

  @override
  Future<void> destroy() async => calls.add('destroy');
}

// Fake has a const constructor and no native handle, so no native library is loaded.
class _Login extends Fake implements LaunchAtLogin {
  final List<String> calls = [];

  @override
  bool isEnabled = false;

  @override
  bool enable() {
    calls.add('enable');
    return isEnabled = true;
  }

  @override
  bool disable() {
    calls.add('disable');
    isEnabled = false;
    return true;
  }
}

class _Tray extends Fake implements TrayIcon {
  _Tray({this.broken = false});

  final bool broken;

  @override
  Stream<String> get selections => const Stream.empty();

  @override
  Future<void> show() async => broken ? throw StateError('no tray') : null;

  @override
  Future<void> setMenu(List<TrayMenuItem> items) async {}
}

void main() {
  test('W1: the close button asks, and does not close the window', () async {
    final plugin = _Plugin();
    final window = AppWindow(plugin);
    expect(plugin.calls, isEmpty, reason: 'until something listens, the window closes as usual');
    var asked = 0;
    window.closeRequests.listen((_) => asked++);
    expect(plugin.calls, ['preventClose true']);

    plugin.listener!.onWindowClose();
    await pumpEventQueue();
    expect(asked, 1);
    expect(plugin.calls, ['preventClose true']);
  });

  test('W2 and W3: show focuses the window too, hide and destroy go to the plugin', () async {
    final plugin = _Plugin();
    final window = AppWindow(plugin);
    await window.hide();
    await window.show();
    await window.destroy();
    expect(plugin.calls, ['hide', 'show', 'focus', 'destroy']);
  });

  test('without a tray icon the close button still closes the window', () async {
    final plugin = _Plugin();
    final shell = DesktopShell(
      window: AppWindow(plugin),
      tray: _Tray(broken: true),
      launchAtStartup: LoginItem(_Login()),
      engine: FakeEngineHost(),
    );
    await expectLater(shell.start(), throwsStateError);
    expect(plugin.calls, isEmpty, reason: 'nothing could bring a hidden window back');
  });

  test('L1 and L2: Start at login goes to the plugin', () async {
    final login = _Login();
    final shell = DesktopShell(
      window: AppWindow(_Plugin()),
      tray: _Tray(),
      launchAtStartup: LoginItem(login),
      engine: FakeEngineHost(),
    );
    expect(await shell.startAtLogin(), isFalse);
    await shell.setStartAtLogin(true);
    expect(await shell.startAtLogin(), isTrue);
    await shell.setStartAtLogin(false);
    expect(await shell.startAtLogin(), isFalse);
    expect(login.calls, ['enable', 'disable']);
  });
}
