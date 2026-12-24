// The host screen: the host's route badge and its services as tiles, each with its local port and copy
// address (docs/cli.md#the-app).
import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../app_controller.dart';
import '../engine/ipc_codec.dart' show IpcDesync;
import '../keys/fingerprint.dart';
import '../store/host_store.dart';
import 'access_cards.dart';
import 'service_tile.dart';

/// Shows one host (docs/cli.md#the-app).
///
/// The route badge shows LAN, Direct or Relay for the route the controller reports; Looking for host...
/// while the route is looking; and Can't reach host, with the host's error code, only when the route is
/// unreachable. The services are tiles, one per service, built from the controller's view of the host.
///
/// A server with another identity than the pinned one, and a host that wants a PIN, each ask in a card above the services
/// (access_cards.dart). The pinned identity is shown below them, for comparing with `holebridge key`.
///
/// Opening the screen connects the host (AppController.connect). The screen follows [controller]. A port
/// set by hand on a tile is saved with [store] (HostStore.savePort), and the screen then reconnects the
/// host (AppController.reconnect), so the new port is sent with the connect.
class HostScreen extends StatefulWidget {
  const HostScreen({
    required this.controller,
    required this.store,
    required this.hostId,
    this.vpnMode = false,
    this.onOpenHosts,
    this.onOpenSettings,
    this.onOpenService,
    super.key,
  });

  /// The controller that drives the engine and holds the host's view.
  final AppController controller;

  /// The store that holds the host and its remembered ports.
  final HostStore store;

  /// The id of the host the screen shows.
  final String hostId;

  /// Whether VPN mode is on. Copy address then copies the service's name instead of `127.0.0.1:<port>`.
  final bool vpnMode;

  /// Runs when the Hosts button in the app bar is pressed. Null hides the button.
  final VoidCallback? onOpenHosts;

  /// Runs when the Settings button in the app bar is pressed. Null hides the button.
  final VoidCallback? onOpenSettings;

  /// Runs when Open or Try opening is pressed on a tile, with the service as the tile shows it at that press
  /// (its port and kind are current; nothing is kept between presses). Null disables both buttons, as when
  /// the app has no browser to open the service in.
  final void Function(ServiceView service)? onOpenService;

  @override
  State<HostScreen> createState() => _HostScreenState();
}

const _engineNotice = 'The app engine did not answer. Try again.';

class _HostScreenState extends State<HostScreen> {
  /// Whether the engine did not answer the last connect or reconnect, so the screen says so.
  bool _engineDown = false;

  @override
  void initState() {
    super.initState();
    unawaited(_engine(() => widget.controller.connect(widget.hostId)));
  }

  /// Runs one engine call of the screen. A call that throws StateError (the engine is not running),
  /// TimeoutException or IpcDesync means the engine did not answer, as in AddHostScreen, and the screen
  /// shows the notice until a call succeeds. Any other error is a bug and goes on up.
  Future<void> _engine(Future<void> Function() call) async {
    var down = false;
    try {
      await call();
    } on StateError {
      down = true;
    } on TimeoutException {
      down = true;
    } on IpcDesync {
      down = true;
    }
    if (mounted && down != _engineDown) setState(() => _engineDown = down);
  }

  /// Saves a port the user set by hand for [service], then reconnects the host so the engine binds it.
  Future<void> _setPort(String service, int port) async {
    await widget.store.savePort(widget.hostId, service, port);
    await _engine(() => widget.controller.reconnect(widget.hostId));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final view = widget.controller.view(widget.hostId);
        final name = widget.controller.hosts.where((host) => host.id == widget.hostId).firstOrNull?.name ?? '';
        final onOpenService = widget.onOpenService;
        return Scaffold(
          appBar: AppBar(
            title: Text(name),
            actions: [
              if (widget.onOpenHosts != null)
                IconButton(
                  icon: const Icon(Icons.dns),
                  tooltip: 'Hosts',
                  onPressed: widget.onOpenHosts,
                ),
              if (widget.onOpenSettings != null)
                IconButton(
                  icon: const Icon(Icons.settings),
                  tooltip: 'Settings',
                  onPressed: widget.onOpenSettings,
                ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _RouteBadge(route: view.route, errorCode: view.lastErrorCode),
              if (view.refusedIdentity case final refused?)
                IdentityWarning(
                  known: view.identity,
                  refused: refused,
                  onStop: () => unawaited(_engine(() => widget.controller.stopHost(widget.hostId))),
                  onTrust: () => unawaited(_engine(() => widget.controller.trustIdentity(widget.hostId))),
                ),
              if (view.pinPrompt case final prompt?)
                PinCard(
                  prompt: prompt,
                  onSubmit: (pin) => unawaited(_engine(() => widget.controller.submitPin(widget.hostId, pin))),
                ),
              if (_engineDown) ...[const SizedBox(height: 8), const Text(_engineNotice)],
              // iOS stops the app's network in the background. VPN mode runs outside the app.
              if (defaultTargetPlatform == TargetPlatform.iOS && !widget.vpnMode) ...[
                const SizedBox(height: 8),
                const Text(
                  'The services work only while HoleBridge is open on the screen. VPN mode in Settings lifts this limit.',
                ),
              ],
              const SizedBox(height: 16),
              for (final service in view.services)
                ServiceTile(
                  service: service,
                  hostName: name,
                  vpnMode: widget.vpnMode,
                  onSetPort: (port) => _setPort(service.name, port),
                  onOpen: onOpenService == null
                      ? null
                      : () => onOpenService(service),
                ),
              if (view.identity.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text(
                  'Server identity: ${fingerprint(view.identity)}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// The route badge (docs/cli.md#the-app): LAN, Direct or Relay; Looking for host... while a lookup runs;
/// and Can't reach host, with the error code, only while the route is unreachable. Nothing is shown when
/// no session is up and no search runs.
///
/// The error code is not shown while the engine searches again, even though the controller keeps the code
/// of the failed lookup until a route comes up.
class _RouteBadge extends StatelessWidget {
  const _RouteBadge({required this.route, this.errorCode});

  /// lan, direct, relay, looking, unreachable, or empty.
  final String route;

  /// The last error code of the host, or null.
  final String? errorCode;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    if (route == 'unreachable') {
      final code = errorCode;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text("Can't reach host", style: text.titleMedium),
          if (code != null) Text(code, style: text.labelLarge),
        ],
      );
    }
    final label = switch (route) {
      'lan' => 'LAN',
      'direct' => 'Direct',
      'relay' => 'Relay',
      'looking' => 'Looking for host...',
      _ => null,
    };
    if (label == null) return const SizedBox.shrink();
    return Text(label, style: text.titleMedium);
  }
}
