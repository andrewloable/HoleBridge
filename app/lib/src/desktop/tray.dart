// The desktop shell: a tray icon that lists the hosts and their routes, closing the window to the tray
// while the engine keeps running, and Start at login (docs/architecture.md#sessions-and-reconnects,
// docs/architecture.md#platforms). The plugins sit behind the small interfaces below, so the tests fake
// them.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:tray_manager/tray_manager.dart';

import '../engine/engine_host.dart';

/// The tray icon files: copies of the app icon, declared in pubspec.yaml. tray_manager reads an icon by
/// its asset path, and Windows needs the ICO.
const _iconPng = 'assets/tray/app_icon.png';
const _iconIco = 'assets/tray/app_icon.ico';

/// The app window. Nothing implements it for the app yet: the window plugin that close-to-tray needs is
/// not approved (see the notes of HoleBridge-5vk.21).
abstract interface class DesktopWindow {
  /// Hides the window. The app keeps running.
  Future<void> hide();

  /// Shows the hidden window and brings it to the front. The menu's Open HoleBridge calls it.
  Future<void> show();

  /// Closes the window and ends the app.
  Future<void> destroy();

  /// Emits each time the user asks to close the window. The shell answers each one with a hide.
  Stream<void> get closeRequests;
}

/// The tray icon: the menu bar on macOS, the system tray on Windows, the panel on Linux. [TrayManagerIcon]
/// is the implementation the app uses.
abstract interface class TrayIcon {
  /// Shows the icon.
  Future<void> show();

  /// Replaces the menu the icon shows.
  Future<void> setMenu(List<TrayMenuItem> items);

  /// Emits the id of each menu item the user picks.
  Stream<String> get selections;
}

/// One entry of the tray menu.
class TrayMenuItem {
  const TrayMenuItem({required this.id, required this.label});

  /// What a pick emits, so the shell can tell the items apart.
  final String id;

  /// The text the menu shows.
  final String label;
}

/// Start at login, through the platform's launch-at-login mechanism. Nothing implements it for the app
/// yet: tray_manager does not cover it, and the package that does is not approved (see the notes of
/// HoleBridge-5vk.21).
abstract interface class LaunchAtStartup {
  Future<bool> isEnabled();
  Future<void> enable();
  Future<void> disable();
}

/// One host as the tray menu lists it.
class TrayHost {
  const TrayHost({required this.id, required this.name, required this.route});

  final String id;

  /// The name the user gave the host.
  final String name;

  /// lan, direct, relay, looking or unreachable, or empty when no session is up and no search runs.
  final String route;
}

/// The tray icon through tray_manager. A menu pick comes back on [selections] as the id of its
/// TrayMenuItem.
class TrayManagerIcon with TrayListener implements TrayIcon {
  final StreamController<String> _selections = StreamController<String>.broadcast();

  /// The menu to show. It waits for the icon: tray_manager's Linux side sets the menu on the indicator,
  /// which exists only once the icon is shown.
  Menu? _menu;

  bool _shown = false;

  @override
  Future<void> show() async {
    if (!_shown) {
      _shown = true;
      trayManager.addListener(this);
    }
    await trayManager.setIcon(Platform.isWindows ? _iconIco : _iconPng);
    final menu = _menu;
    if (menu != null) await trayManager.setContextMenu(menu);
  }

  @override
  Future<void> setMenu(List<TrayMenuItem> items) async {
    final menu = Menu(
      items: [for (final item in items) MenuItem(key: item.id, label: item.label)],
    );
    _menu = menu;
    if (_shown) await trayManager.setContextMenu(menu);
  }

  @override
  Stream<String> get selections => _selections.stream;

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    final id = menuItem.key;
    if (id != null) _selections.add(id);
  }
}

/// Wires the window, the tray and Start at login to the engine. Closing the window hides it and the
/// engine keeps running. Quit stops the engine and ends the app.
class DesktopShell {
  DesktopShell({
    required this.window,
    required this.tray,
    required this.launchAtStartup,
    required this.engine,
  });

  final DesktopWindow window;
  final TrayIcon tray;
  final LaunchAtStartup launchAtStartup;
  final EngineHost engine;

  /// The ids of the fixed menu items. A host's line is `host:<id>`.
  static const _openId = 'open';
  static const _quitId = 'quit';
  static const _hostPrefix = 'host:';

  /// The hosts the menu lists, as updateHosts last gave them.
  List<TrayHost> _hosts = const [];

  bool _started = false;

  /// Shows the tray icon and starts handling close requests and menu picks. Call once. The engine must
  /// already be running: start does not start it.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    window.closeRequests.listen((_) => unawaited(window.hide()));
    tray.selections.listen((id) => unawaited(_pick(id)));
    await tray.show();
    await tray.setMenu(_menu());
  }

  /// Replaces the hosts the menu lists, with their routes. The app calls it when the controller changes.
  Future<void> updateHosts(List<TrayHost> hosts) {
    _hosts = List.of(hosts);
    return tray.setMenu(_menu());
  }

  /// Whether Start at login is on.
  Future<bool> startAtLogin() => launchAtStartup.isEnabled();

  /// Turns Start at login on or off.
  Future<void> setStartAtLogin(bool enabled) =>
      enabled ? launchAtStartup.enable() : launchAtStartup.disable();

  /// Stops the engine and ends the app. The menu's Quit calls it. The window is destroyed even when the
  /// engine fails to stop.
  Future<void> quit() async {
    try {
      await engine.stop();
    } finally {
      await window.destroy();
    }
  }

  /// The menu: Open HoleBridge, one line per host, then Quit.
  List<TrayMenuItem> _menu() => [
    const TrayMenuItem(id: _openId, label: 'Open HoleBridge'),
    for (final host in _hosts) TrayMenuItem(id: '$_hostPrefix${host.id}', label: _hostLabel(host)),
    const TrayMenuItem(id: _quitId, label: 'Quit'),
  ];

  static String _hostLabel(TrayHost host) =>
      host.route.isEmpty ? host.name : '${host.name} (${host.route})';

  /// Runs what a picked menu item does. A host's line does nothing yet: the design names no action.
  Future<void> _pick(String id) async {
    switch (id) {
      case _openId:
        await window.show();
      case _quitId:
        await quit();
    }
  }
}
