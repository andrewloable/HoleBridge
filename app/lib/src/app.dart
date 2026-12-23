// The app root: starts the engine, registers the engine lifecycle once the engine runs, and shows the
// screens (docs/cli.md#the-app, docs/architecture.md#sessions-and-reconnects). It holds no business logic:
// AppController owns every engine request, and the screens take what they need from it.
import 'dart:async';
import 'dart:io' as io show Platform;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_controller.dart';
import 'browser/browser_mode.dart';
import 'browser/browser_screen.dart';
import 'browser/cert_trust.dart';
import 'browser/origin_map.dart';
import 'browser/platform_adapter.dart';
import 'browser/profiles.dart';
import 'browser/webview_adapter.dart';
import 'browser/webview_profile.dart';
import 'browser/webview_shim_channel.dart';
import 'engine/engine_host.dart';
import 'engine/ipc_codec.dart' show IpcDesync;
import 'engine/lifecycle.dart';
import 'errors.g.dart';
import 'links/incoming_links.dart';
import 'store/host_store.dart';
import 'tv/tv_focus.dart';
import 'ui/add_host_screen.dart';
import 'ui/diagnostics_screen.dart';
import 'ui/error_view.dart';
import 'ui/handoff_send_screen.dart';
import 'ui/handoff_tv_screen.dart';
import 'ui/home_screen.dart';
import 'ui/host_screen.dart';
import 'ui/service_tile.dart' show vpnNameOf;
import 'ui/settings_screen.dart';
import 'vpn/vpn_controller.dart';

/// The app version (app/pubspec.yaml), the engine's package version (app/engine/package.json, the only
/// engine version there is) and the wire protocol version (docs/architecture.md, wire protocol v1).
const _appVersion = '1.0.0';
const _engineVersion = '0.0.0';
const _protocolVersion = '1';

/// The code of an engine that did not start (spec/errors.json).
const _engineDownCode = 'HB-ENGINE-DOWN';

/// Probes this device's WebView (lib/src/browser/webview_profile.dart): the Android shim, and the OS version
/// on iOS and macOS.
Future<WebViewProbe> _probeWebView() => probeWebView(
  platform: defaultTargetPlatform,
  shim: const MethodChannelWebViewShim(),
  operatingSystemVersion: io.Platform.operatingSystemVersion,
);

/// What a device without a usable WebView reports, also before the probe has answered.
const _noWebViewProbe = WebViewProbe(webViewAvailable: false, perServiceStorage: false);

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
    this.links,
    this.createWebView,
    this.profiles,
    this.webViewProbe,
    this.launchExternal,
  });

  final EngineHost host;
  final HostStore store;

  /// The platform family the engine lifecycle follows.
  final Platform platform;

  /// Asks whether this device is an Android TV (lib/src/tv/tv_detect.dart). Null, the default, means not a TV.
  /// The answer is read once, at start, and a failed or slow answer (over 2 s) counts as not a TV.
  final Future<bool> Function()? detectTv;

  /// The links the app is opened with, the first one included (the app_links plugin in lib/main.dart). A key
  /// link opens Add host with the link filled in, a handoff link opens the handoff send screen, and anything
  /// else shows its error (lib/src/links/incoming_links.dart). Null, the default, means no links.
  final Stream<String>? links;

  /// Creates the in-app browser's WebViews. Null, the default, is the real adapter (webViewFor).
  final WebViewFactory? createWebView;

  /// The per-service storage profiles of separate mode. Null, the default, is the platform's stores
  /// (openStoreProfile).
  final Profiles? profiles;

  /// Probes the WebView once, at start, for the browser mode. Null, the default, is probeWebView over the Android
  /// shim. A probe that fails counts as no WebView.
  final Future<WebViewProbe> Function()? webViewProbe;

  /// Opens an address in the system browser. Null, the default, is url_launcher as an external application.
  final Future<bool> Function(Uri url)? launchExternal;

  @override
  State<HoleBridgeApp> createState() => _HoleBridgeAppState();
}

class _HoleBridgeAppState extends State<HoleBridgeApp> {
  late final AppController _controller = AppController(widget.host, widget.store);

  /// VPN mode, on the channel the Android VpnService answers (app/android, VpnChannel). The switch is shown on
  /// Android only, so other platforms never call the channel.
  late final VpnController _vpn = VpnController(_controller, widget.store, const MethodChannel('holebridge/vpn'));
  late final EngineLifecycle _lifecycle = EngineLifecycle(widget.host, _vpn, widget.platform);

  /// The home screen follows this. A ValueNotifier, not a rebuilt MaterialApp.home, because the navigator
  /// keeps the first home it built.
  final ValueNotifier<_Engine> _engine = ValueNotifier(_Engine.starting);

  /// The navigator of the app, so a screen's Settings button can push the settings route.
  final GlobalKey<NavigatorState> _navigator = GlobalKey<NavigatorState>();

  /// The messenger of the app, for the error of a link that is not valid.
  final GlobalKey<ScaffoldMessengerState> _messenger = GlobalKey<ScaffoldMessengerState>();

  /// The listener on [HoleBridgeApp.links], or null when the app gets no links.
  StreamSubscription<String>? _links;

  /// Links that arrived before the engine ran, opened once it runs: the screens they open send requests.
  final List<LinkAction> _waitingLinks = [];

  /// Whether the lifecycle observer and the controller listener are added, so teardown removes them only
  /// when they were added.
  bool _observing = false;

  /// Whether the engine has started once. A retry restarts a started engine through the controller, and
  /// starts a host that never started.
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _engine.addListener(_openWaitingLinks);
    _links = widget.links?.listen((text) => _openLink(actionFor(text)));
    unawaited(_start());
  }

  /// Whether this device is a TV. It is set in _start, before the first screen shows, so the add-host screen
  /// and the browser mode are built with the answer.
  bool _isTv = false;

  /// What the WebView probe found, read by [_browserMode]. The probe starts in _start, next to [_isTv], and
  /// does not hold the first screen; until it answers this is no WebView.
  WebViewProbe _probe = _noWebViewProbe;

  /// Probes the WebView once. A probe that throws reports no WebView, so the browser falls back to the system
  /// browser (or the address on a TV).
  Future<WebViewProbe> _probeOnce() async {
    try {
      return await (widget.webViewProbe ?? _probeWebView)();
    } catch (_) {
      return _noWebViewProbe;
    }
  }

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
    // Not awaited: the mode is read when a service opens, and until the probe answers it is no WebView.
    unawaited(_probeOnce().then((probe) => _probe = probe));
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
    unawaited(_links?.cancel());
    _vpn.dispose();
    _controller.dispose();
    _engine.dispose();
    super.dispose();
  }

  /// Pushes the settings route. The Settings buttons of the home and host screens call it.
  void _openSettings() => unawaited(_navigator.currentState?.pushNamed<void>('/settings'));

  /// Opens what a link the app was opened with asks for (lib/src/links/incoming_links.dart): Add host with the
  /// key link filled in, the handoff send screen, or the error of a link that is not valid. A link that
  /// arrives before the engine runs waits for it.
  void _openLink(LinkAction action) {
    final navigator = _navigator.currentState;
    if (navigator == null || _engine.value != _Engine.running) {
      _waitingLinks.add(action);
      return;
    }
    switch (action) {
      case AddHostFromLink(:final link):
        unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => _addHostScreen(initialLink: link))));
      case SendHandoff(:final link):
        final client = _controller.engineClient;
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => HandoffSendScreen(link: link, client: client, store: widget.store),
            ),
          ),
        );
      case InvalidLink(:final code):
        _messenger.currentState?.showSnackBar(SnackBar(content: Text('$code: ${errorCatalog[code]?.title ?? ''}')));
    }
  }

  /// Opens the links that waited for the engine, once it runs.
  void _openWaitingLinks() {
    if (_engine.value != _Engine.running || _waitingLinks.isEmpty) return;
    final waiting = List<LinkAction>.of(_waitingLinks);
    _waitingLinks.clear();
    // After this frame: the navigator may be rebuilding for the engine that just started.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) waiting.forEach(_openLink);
    });
  }

  /// The add-host screen, with [initialLink] when a key link opened the app.
  Widget _addHostScreen({String? initialLink}) => AddHostScreen(
    controller: _controller,
    store: widget.store,
    isTv: _isTv,
    hostScreenBuilder: (context, hostId) => _hostScreen(hostId),
    onAddFromPhone: _isTv ? _openHandoff : null,
    onOpenSettings: _openSettings,
    initialLink: initialLink,
  );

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

  /// The browser mode of this device (docs/architecture.md#the-in-app-browser), from the WebView probe: separate
  /// with per-service storage, shared with a WebView only, and without a WebView the system browser, or the
  /// address only on a TV. Linux has no WebView whatever the probe says (platformCaps).
  BrowserMode get _browserMode => modeFor(
    platformCaps(
      platform: defaultTargetPlatform,
      isTv: _isTv,
      webViewAvailable: _probe.webViewAvailable,
      perServiceStorage: _probe.perServiceStorage,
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
    final host = await _hostOf(hostId);
    final lanAddresses = await widget.store.lanAddresses(hostId);
    if (host == null || !mounted) return;
    final vpnMode = _vpn.enabled;
    final vpnName = vpnMode ? vpnNameOf(service.name, host.name) : null;
    // Links to a service's real address (a host LAN address at its port, or a listed origin) map onto the tunnel.
    final originContext = OriginContext(
      lanAddresses: lanAddresses,
      services: [
        for (final s in _controller.view(hostId).services)
          ServiceOrigin(
            name: s.name,
            kind: s.kind,
            portHint: s.portHint,
            origins: s.origins,
            localPort: s.port,
            vpnName: vpnNameOf(s.name, host.name),
          ),
      ],
      vpnMode: vpnMode,
    );
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => BrowserScreen(
            hostId: hostId,
            service: service,
            mode: _browserMode,
            isTv: _isTv,
            tryOpening: service.kind == 'unknown',
            originContext: originContext,
            vpnName: vpnName,
            profiles: widget.profiles ?? const PlatformProfiles(openStoreProfile),
            trust: CertTrust(widget.store),
            createWebView: widget.createWebView ?? webViewFor,
            launchExternal: widget.launchExternal ?? _launchExternal,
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
      '/add-host' => _addHostScreen(),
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
      scaffoldMessengerKey: _messenger,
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
