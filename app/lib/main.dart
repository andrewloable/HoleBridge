// The app's entry point. It runs the real wiring: the platform engine host, the secure store and the app
// root (src/app.dart), which builds the controller, the engine lifecycle and the screens.
import 'dart:async';
import 'dart:io' as io;

import 'package:app_links/app_links.dart';
import 'package:flutter/widgets.dart';
import 'package:nativeapi/nativeapi.dart' show Application, ApplicationSecondInstanceEvent;

import 'src/app.dart';
import 'src/desktop/desktop.dart';
import 'src/desktop/tray.dart';
import 'src/engine/engine_host.dart';
import 'src/engine/lifecycle.dart';
import 'src/store/host_store.dart';
import 'src/store/secure_backend.dart';
import 'src/tv/tv_detect.dart';
import 'src/vpn/tunnel_engine.dart';
import 'src/vpn/vpn_controller.dart' show vpnChannel;

void main() {
  // AppLinks talks to the platform before runApp, which needs the binding.
  WidgetsFlutterBinding.ensureInitialized();
  final host = io.Platform.isIOS ? TunnelEngineHost(EngineHost(), vpnChannel) : EngineHost();
  final platform = _runningPlatform();
  runApp(
    HoleBridgeApp(
      host: host,
      store: HostStore(SecureStorageBackend()),
      platform: platform,
      desktop: platform == Platform.desktop ? _desktopShell(host) : null,
      detectTv: detectTv,
      // The first link and every later one (app_links streams both).
      links: AppLinks().stringLinkStream,
    ),
  );
}

/// The desktop shell over the real plugins. Closing the window only hides it, so the app may still run when the user starts
/// it again: then the first app shows its window, and this one ends.
DesktopShell _desktopShell(EngineHost host) {
  if (!Application.instance.requestSingleInstanceLock(desktopAppId, const [])) io.exit(0);
  final window = AppWindow();
  Application.instance.addListener((event) {
    if (event is ApplicationSecondInstanceEvent) unawaited(window.show());
  });
  return DesktopShell(window: window, tray: TrayManagerIcon(), launchAtStartup: LoginItem(), engine: host);
}

/// The platform family this run is on, for the engine lifecycle. Android covers phones and TVs, which
/// run the same APK. Desktop covers macOS, Linux and Windows.
Platform _runningPlatform() {
  if (io.Platform.isAndroid) return Platform.android;
  if (io.Platform.isIOS) return Platform.ios;
  return Platform.desktop;
}
