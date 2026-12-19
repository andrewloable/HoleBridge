// The app root: starts the engine, registers the engine lifecycle once the engine runs, and shows the
// screens (docs/cli.md#the-app, docs/architecture.md#sessions-and-reconnects). It holds no business logic:
// AppController owns every engine request, and the screens take what they need from it.
import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_controller.dart';
import 'browser/browser_mode.dart';
import 'browser/browser_screen.dart';
import 'browser/cert_trust.dart';
import 'browser/origin_map.dart';
import 'browser/platform_adapter.dart';
import 'browser/profiles.dart';
import 'engine/engine_host.dart';
import 'engine/ipc_codec.dart' show IpcDesync;
import 'engine/lifecycle.dart';
import 'store/host_store.dart';
import 'tv/tv_focus.dart';
import 'ui/add_host_screen.dart';
import 'ui/diagnostics_screen.dart';
import 'ui/error_view.dart';
import 'ui/handoff_tv_screen.dart';
import 'ui/home_screen.dart';
import 'ui/host_screen.dart';
import 'ui/service_tile.dart' show vpnNameOf;
import 'ui/settings_screen.dart';
import 'vpn/vpn_mode_control.dart';

/// The app version (app/pubspec.yaml), the engine's package version (app/engine/package.json, the only
/// engine version there is) and the wire protocol version (docs/architecture.md, wire protocol v1).
const _appVersion = '1.0.0';
const _engineVersion = '0.0.0';
const _protocolVersion = '1';

/// The code of an engine that did not start (spec/errors.json).
const _engineDownCode = 'HB-ENGINE-DOWN';

/// VPN mode until the VPN controller exists. It is off, and turning it on is refused, which the settings
/// screen shows as a notice.
// ponytail: stub until HoleBridge-hb5.5.9 (VpnController) lands; swap it in where this is passed.
class _VpnNotReady implements VpnState, VpnModeControl {
  const _VpnNotReady();

  @override
  bool get enabled => false;

  @override
  Future<void> enable() async {
    throw PlatformException(code: 'vpn-not-ready');
  }

  @override
  Future<void> disable() async {}
}

/// Stands in for the WebView adapter until HoleBridge-hb5.8.22 (the owner's choice of WebView plugin) lands.
/// No platform has a WebView yet, so the browser mode is system (_HoleBridgeAppState._browserMode) and the
/// browser screen never asks for a profile or a view. If it asks anyway, these throw, and the screen shows
/// its own "Could not open this service." instead of crashing.
const _noWebViewMessage = 'no WebView adapter yet (HoleBridge-hb5.8.22)';

BrowserWebView _noWebView(Object? profile, WebViewHandlers handlers) =>
    throw UnsupportedError(_noWebViewMessage);

Future<Object> _noStore(String storeId) => throw UnsupportedError(_noWebViewMessage);

/// Opens a service's address in the system browser (BrowserScreen.launchExternal).
Future<bool> _launchExternal(Uri url) => launchUrl(url, mode: LaunchMode.externalApplication);

/// Draws the handoff link of Add from phone as a QR code (HandoffQrBuilder). Black modules on white, with a
/// quiet zone of white around them, so a phone camera reads it on a TV's dark theme. The link is only the
/// data: the label stays the default, never the link, and nothing shows it as text.
Widget _handoffQr(BuildContext context, String link) => QrImageView(
  data: link,
  size: 280,
  padding: const EdgeInsets.all(16),
  backgroundColor: Colors.white,
);

/// Where the engine is: starting, running, or failed to start.
enum _Engine { starting, running, failed }

/// The app root. The app passes the real [host], [store] and [platform] (lib/main.dart); tests pass fakes.
///
/// The controller and the lifecycle are built here. The engine starts in initState. The lifecycle
/// observer and the controller listener are added once the engine runs, and removed on teardown. A
/// failed start, or a restart that fails after a crash, shows HB-ENGINE-DOWN with a retry.
class HoleBridgeApp extends StatefulWidget {
  const HoleBridgeApp({
    super.key,
    required this.host,
    required this.store,
    required this.platform,
    this.detectTv,
  });

  final EngineHost host;
  final HostStore store;

  /// The platform family the engine lifecycle follows.
  final Platform platform;

  /// Asks whether this device is an Android TV (lib/src/tv/tv_detect.dart). Null, the default, means not a TV.
  /// The answer is read once, at start, and a failed or slow answer (over 2 s) counts as not a TV.
  final Future<bool> Function()? detectTv;

  @override
  State<HoleBridgeApp> createState() => _HoleBridgeAppState();
}

class _HoleBridgeAppState extends State<HoleBridgeApp> {
  static const _vpn = _VpnNotReady();

  late final AppController _controller = AppController(widget.host, widget.store);
  late final EngineLifecycle _lifecycle = EngineLifecycle(widget.host, _vpn, widget.platform);

  /// The home screen follows this. A ValueNotifier, not a rebuilt MaterialApp.home, because the navigator
  /// keeps the first home it built.
  final ValueNotifier<_Engine> _engine = ValueNotifier(_Engine.starting);

  /// The navigator of the app, so a screen's Settings button can push the settings route.
  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();

  /// Whether the lifecycle observer and the controller listener are added, so teardown removes them only
  /// when they were added.
  bool _observing = false;

  /// Whether the engine has started once. A retry restarts a started engine through the controller, and
  /// starts a host that never started.
  bool _started = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  /// Whether this device is a TV. It is set in _start, before the first screen shows, so the add-host screen
  /// and the browser mode are built with the answer.
  bool _isTv = false;

  /// Asks whether this device is a TV. Without a detect function it is false. A detect that throws, or
  /// takes more than 2 s, is false too, so a missing or slow answer never holds the first screen.
  Future<bool> _detectTv() async {
    final detect = widget.detectTv;
    if (detect == null) return false;
    try {
      return await detect().timeout(const Duration(seconds: 2), onTimeout: () => false);
    } catch (_) {
      return false;
    }
  }

  /// Starts the engine. The observer and the listener are added only after the start succeeds, so a
  /// failed start has no lifecycle calls waiting to reach the engine.
  Future<void> _start() async {
    _engine.value = _Engine.starting;
    try {
      await _controller.start();
    } catch (_) {
      // The error text is not shown or kept: the failed screen shows the code only.
      if (mounted) _engine.value = _Engine.failed;
      return;
    }
    _isTv = await _detectTv();
    if (!mounted) return;
    _started = true;
    if (!_observing) {
      _controller.addListener(_onController);
      WidgetsBinding.instance.addObserver(_lifecycle);
      _observing = true;
    }
    _engine.value = _Engine.running;
  }

  /// Retry from the engine-down screen. After a start, it restarts the engine through the controller: a
  /// restart that fails sets HB-ENGINE-DOWN again, and a restart that works clears it. Before a start, it
  /// starts again (see _EngineDownScreen).
  Future<void> _retry() async {
    if (_started) {
      await _controller.restartEngine();
    } else {
      await _start();
    }
  }

  /// Follows the controller's HB-ENGINE-DOWN: a restart after a crash that fails shows the engine-down
  /// screen, and a later restart that works shows the home screen again.
  void _onController() {
    if (!mounted) return;
    final down = _controller.lastErrorCode == _engineDownCode;
    if (down && _engine.value == _Engine.running) {
      _engine.value = _Engine.failed;
    } else if (!down && _engine.value == _Engine.failed) {
      _engine.value = _Engine.running;
    }
  }

  @override
  void dispose() {
    if (_observing) {
      _controller.removeListener(_onController);
      WidgetsBinding.instance.removeObserver(_lifecycle);
    }
    _observing = false;
    _controller.dispose();
    _engine.dispose();
    super.dispose();
  }

  /// Pushes the settings route. The Settings buttons of the home and host screens call it.
  void _openSettings() => unawaited(_navigator.currentState?.pushNamed<void>('/settings'));

  /// Pushes the TV handoff screen of Add from phone (docs/architecture.md#adding-a-host-to-a-tv-handoff). The
  /// add-host screens offer Add from phone only on a TV, and only once the engine runs, so the client is there;
  /// a press with the engine not running does nothing.
  void _openHandoff() {
    final navigator = _navigator.currentState;
    if (navigator == null || _engine.value != _Engine.running) return;
    final client = _controller.engineClient;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => HandoffTvScreen(
            client: client,
            controller: _controller,
            store: widget.store,
            hostScreenBuilder: (context, hostId) => _hostScreen(hostId),
            qrBuilder: _handoffQr,
          ),
        ),
      ),
    );
  }

  /// The browser mode of this device (docs/architecture.md#the-in-app-browser). Without a WebView every platform
  /// gets system, so a web service opens in the system browser, except a TV, which gets addressOnly and shows
  /// the address instead.
  BrowserMode get _browserMode => modeFor(
    platformCaps(
      platform: defaultTargetPlatform,
      isTv: _isTv,
      webViewAvailable: false,
      perServiceStorage: false,
    ),
  );

  /// The stored host with id [hostId], or null when it is not stored.
  Future<Host?> _hostOf(String hostId) async {
    for (final host in await widget.store.hosts()) {
      if (host.id == hostId) return host;
    }
    return null;
  }

  /// Pushes the browser screen for one service of host [hostId]. Each tap builds the screen from [service], the
  /// service as the host screen shows it at that tap, and nothing is kept: the browser screen does not follow a
  /// later change of the port or the VPN name, so the next tap shows the current one.
  Future<void> _openService(String hostId, ServiceView service) async {
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    String? vpnName;
    if (_vpn.enabled) {
      final host = await _hostOf(hostId);
      if (host == null || !mounted) return;
      vpnName = vpnNameOf(service.name, host.name);
    }
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => BrowserScreen(
            hostId: hostId,
            service: service,
            mode: _browserMode,
            tryOpening: service.kind == 'unknown',
            // No page loads without a WebView, so no link is mapped yet. The host's LAN addresses and the
            // services' origins belong here once the WebView arrives (HoleBridge-hb5.8.22).
            originContext: const OriginContext(lanAddresses: [], services: [], vpnMode: false),
            vpnName: vpnName,
            profiles: PlatformProfiles(_noStore),
            trust: CertTrust(widget.store),
            createWebView: _noWebView,
            launchExternal: _launchExternal,
          ),
        ),
      ),
    );
  }

  Widget _hostScreen(String hostId) => HostScreen(
    controller: _controller,
    store: widget.store,
    hostId: hostId,
    vpnMode: _vpn.enabled,
    onOpenSettings: _openSettings,
    onOpenService: (service) => unawaited(_openService(hostId, service)),
  );

  /// The first screen: the spinner until the engine runs, then the home screen. While the engine is down
  /// the navigator sits under the engine-down screen (see _overNavigator), so this shows the spinner there.
  Widget _home() => ValueListenableBuilder<_Engine>(
    valueListenable: _engine,
    builder: (context, engine, _) => switch (engine) {
      _Engine.starting ||
      _Engine.failed => const Scaffold(body: Center(child: CircularProgressIndicator())),
      _Engine.running => HomeScreen(
        controller: _controller,
        store: widget.store,
        isTv: _isTv,
        hostScreenBuilder: (context, hostId) => _hostScreen(hostId),
        onAddFromPhone: _isTv ? _openHandoff : null,
        onOpenSettings: _openSettings,
      ),
    },
  );

  /// Puts the engine-down screen above the navigator while the engine is down, so it covers a pushed route
  /// too. The navigator stays mounted underneath, so its routes keep their state. While covered it is
  /// excluded from focus, so the remote's focus goes to Retry and not to a route beneath, and from
  /// semantics, so a screen reader cannot reach a control beneath the cover.
  Widget _overNavigator(BuildContext context, Widget? child) => ValueListenableBuilder<_Engine>(
    valueListenable: _engine,
    builder: (context, engine, _) {
      final down = engine == _Engine.failed;
      return Stack(
        fit: StackFit.expand,
        children: [
          ExcludeSemantics(
            excluding: down,
            child: ExcludeFocus(
              excluding: down,
              child: TvFocusScope(child: child ?? const SizedBox.shrink()),
            ),
          ),
          if (down) _EngineDownScreen(onRetry: () => unawaited(_retry())),
        ],
      );
    },
  );

  Route<void> _route(RouteSettings settings) => MaterialPageRoute<void>(
    settings: settings,
    builder: (context) => switch (settings.name) {
      '/settings' => SettingsScreen(
        controller: _controller,
        store: widget.store,
        vpn: _vpn,
        onOpenDiagnostics: () => Navigator.of(context).pushNamed('/diagnostics'),
      ),
      '/add-host' => AddHostScreen(
        controller: _controller,
        store: widget.store,
        isTv: _isTv,
        hostScreenBuilder: (context, hostId) => _hostScreen(hostId),
        onAddFromPhone: _isTv ? _openHandoff : null,
        onOpenSettings: _openSettings,
      ),
      '/diagnostics' => _DiagnosticsPage(controller: _controller, store: widget.store),
      '/host' => _hostScreen(settings.arguments! as String),
      _ => _home(),
    },
  );

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HoleBridge',
      navigatorKey: _navigator,
      home: _home(),
      onGenerateRoute: _route,
      builder: _overNavigator,
    );
  }
}

/// Shown above the navigator (see _HoleBridgeAppState._overNavigator) when the engine did not start, or a
/// restart after a crash failed: its code and a retry. Before any start the retry calls AppController.start,
/// because restartEngine needs a client, and a start that failed before it built one has none. After a start
/// the retry calls AppController.restartEngine, which also covers a later failure.
class _EngineDownScreen extends StatelessWidget {
  const _EngineDownScreen({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Expanded(child: ErrorView(_engineDownCode, '')),
            const SizedBox(height: 16),
            FilledButton(autofocus: true, onPressed: onRetry, child: const Text('Retry')),
          ],
        ),
      ),
    ),
  );
}

/// The diagnostics screen with the route and NAT view of the first stored host, from
/// AppController.status. With no host stored, or when the engine does not answer, the screen shows no
/// route and no NAT view, as it does with no session.
class _DiagnosticsPage extends StatefulWidget {
  const _DiagnosticsPage({required this.controller, required this.store});

  final AppController controller;
  final HostStore store;

  @override
  State<_DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<_DiagnosticsPage> {
  late final Future<HostStatus?> _status = _load();

  Future<HostStatus?> _load() async {
    final hosts = await widget.store.hosts();
    if (hosts.isEmpty) return null;
    try {
      return await widget.controller.status(hosts.first.id);
    } on StateError {
      return null;
    } on TimeoutException {
      return null;
    } on IpcDesync {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<HostStatus?>(
    future: _status,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return Scaffold(
          appBar: AppBar(title: const Text('Diagnostics')),
          body: const Center(child: CircularProgressIndicator()),
        );
      }
      final status = snapshot.data;
      return DiagnosticsScreen(
        controller: widget.controller,
        store: widget.store,
        route: status?.route ?? '',
        nat: status?.nat,
        appVersion: _appVersion,
        engineVersion: _engineVersion,
        protocolVersion: _protocolVersion,
      );
    },
  );
}
