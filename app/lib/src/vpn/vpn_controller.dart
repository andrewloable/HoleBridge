// VPN mode in Dart (docs/architecture.md#vpn-mode-android-and-ios, spec/ipc.md vpn.start, vpn.stop and the
// vpn event): asks for consent on the "holebridge/vpn" channel, sends vpn.start through the AppController,
// and starts the VpnService with the engine's SOCKS5 front port.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../engine/ipc_codec.dart';
import '../engine/lifecycle.dart';
import '../store/host_store.dart';
import 'vpn_mode_control.dart';

/// The first and last address a service can get: 198.18.0.2 to 198.18.255.255 as offsets in 198.18.0.0/16.
/// 198.18.0.0 is the network and 198.18.0.1 is the DNS address (spec/ipc.md point 7).
const _firstOffset = 2;
const _lastOffset = 0xffff;

/// Turns VPN mode on and off, for the settings screen and the app.
///
/// Requests to the engine go through the [AppController], which owns them all. Each service keeps its
/// VPN address across starts: the addresses are saved per host (HostStore.saveVpnAddresses) as entries
/// `<service>=<address>`. A service without one gets the lowest free address from 198.18.0.2 up, unique
/// across all hosts; 198.18.0.0 and 198.18.0.1 (the DNS address) are never given. While VPN mode is on, a
/// change of the hosts' services re-sends vpn.start. It notifies when VPN mode turns on or off.
///
/// The VPN outlives the app: it goes on when the app is closed, and Android can end it at any time. [sync]
/// takes over what the platform says.
class VpnController extends ChangeNotifier implements VpnModeControl, VpnState {
  VpnController(this._controller, this._store, this._channel) {
    _controller.addListener(_onControllerChange);
  }

  final AppController _controller;
  final HostStore _store;
  final MethodChannel _channel;

  bool _enabled = false;
  bool _disposed = false;
  Map<({String host, String service}), String> _names = const {};

  /// Where the engine forwards the other DNS queries, as the channel gave it.
  List<String> _dnsUpstream = const [];

  /// The (host name, service) pairs of the last vpn.start, to tell whether the services changed.
  Set<(String, String)> _sent = const {};

  /// The SOCKS5 front port of the last vpn event, which the VpnService was started with.
  int _port = 0;

  /// The end of the enable, disable and re-send calls queued so far, so they run one at a time. It never
  /// completes with an error.
  Future<void> _queue = Future<void>.value();

  /// True while VPN mode is on.
  @override
  bool get enabled => _enabled;

  /// The VPN name of each service, by host name and service, from the last vpn event
  /// (`<service>.<host>.internal`). Service names repeat across hosts, so the key holds both.
  Map<({String host, String service}), String> get names => _names;

  /// Asks for consent first. A refusal leaves VPN mode off and returns normally, so the settings screen
  /// can say approval is needed. Then sends vpn.start with every host's services, their addresses and the
  /// device's DNS servers, saves the addresses, and starts the channel with the vpn event's port.
  @override
  Future<void> enable() => _serial(() async {
    if (_enabled) return;
    final consent = await _channel.invokeMethod<bool>('prepare');
    if (consent != true) return;
    _dnsUpstream = await _channel.invokeListMethod<String>('dnsServers') ?? const [];
    _port = await _start();
    await _channel.invokeMethod<void>('start', {'socksPort': _port});
    _setEnabled(true);
  });

  /// Stops the channel and sends vpn.stop.
  @override
  Future<void> disable() => _serial(() async {
    if (!_enabled) return;
    await _channel.invokeMethod<void>('stop');
    _setEnabled(false);
    await _controller.stopVpn();
  });

  /// Asks the channel whether the VPN runs, and follows it. A VPN that runs since before the app was opened
  /// turns VPN mode on, without asking for consent; one that the system or another VPN app ended turns it off.
  Future<void> sync() => _serial(() async {
    final status = await _channel.invokeMapMethod<String, bool>('status');
    final running = status?['running'] ?? false;
    if (running == _enabled) return;
    _setEnabled(running);
    if (!running) {
      await _controller.stopVpn();
      return;
    }
    _dnsUpstream = await _channel.invokeListMethod<String>('dnsServers') ?? const [];
    // The engine answers at once for the hosts it still has. Waiting for them keeps their names up.
    await Future.wait([
      for (final host in await _store.hosts()) _controller.connect(host.id).catchError((Object _) {}),
    ]).timeout(const Duration(seconds: 2), onTimeout: () => const []);
    _port = await _start();
    await _channel.invokeMethod<void>('start', {'socksPort': _port});
  });

  /// Stops listening to the controller.
  @override
  void dispose() {
    _disposed = true;
    _controller.removeListener(_onControllerChange);
    super.dispose();
  }

  void _setEnabled(bool enabled) {
    _enabled = enabled;
    if (!_disposed) notifyListeners(); // an enable or disable may end after the app is gone
  }

  /// Runs [job] after every call queued before it.
  Future<void> _serial(Future<void> Function() job) {
    final run = _queue.then((_) => job());
    _queue = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  /// Re-sends vpn.start when VPN mode is on and the hosts' services changed. A failure cannot reach a
  /// caller, so it is reported through FlutterError, as the engine lifecycle does.
  void _onControllerChange() {
    if (!_enabled) return;
    _serial(() async {
      if (!_enabled) return;
      if (setEquals(_pairs(await _services()), _sent)) return;
      final port = await _start();
      if (port != _port) {
        _port = port;
        await _channel.invokeMethod<void>('start', {'socksPort': port});
      }
    }).catchError((Object error, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: 'vpn mode'));
    });
  }

  /// The hosts whose services the engine knows, in store order: it refuses a vpn.start that names any other.
  Future<List<(Host, List<ServiceView>)>> _services() async => [
    for (final host in await _store.hosts())
      if (_controller.view(host.id) case final view when view.live) (host, view.services),
  ];

  static Set<(String, String)> _pairs(List<(Host, List<ServiceView>)> hosts) => {
    for (final (host, services) in hosts)
      for (final s in services) (host.name, s.name),
  };

  /// Gives every service its address, sends vpn.start, saves the addresses and names, and returns the
  /// front port of the vpn event.
  Future<int> _start() async {
    final hosts = await _services();
    // Set before the request: a refusal notifies this listener, which must not send the same request again.
    _sent = _pairs(hosts);
    // The hosts the app has not reached yet. Their services come with an event, which sends vpn.start again.
    for (final host in await _store.hosts()) {
      unawaited(_controller.connect(host.id).catchError((Object _) {})); // vpn.start below reports an engine that is down
    }

    // Stored addresses of the services that still exist come first, so each keeps its own. An address
    // already taken (a damaged store) is given again below.
    final offsets = <(String, String), int>{};
    final used = <int>{};
    for (final (host, services) in hosts) {
      final stored = _parse(await _store.vpnAddresses(host.id));
      for (final service in services) {
        final offset = stored[service.name];
        if (offset != null && used.add(offset)) offsets[(host.id, service.name)] = offset;
      }
    }
    var next = _firstOffset;
    for (final (host, services) in hosts) {
      for (final service in services) {
        if (offsets.containsKey((host.id, service.name))) continue;
        while (used.contains(next)) {
          next++;
        }
        if (next > _lastOffset) throw StateError('no VPN address is left in 198.18.0.0/16');
        used.add(next);
        offsets[(host.id, service.name)] = next;
      }
    }

    final event = await _controller.startVpn(
      services: [
        for (final (host, services) in hosts)
          for (final service in services)
            VpnService(
              host: host.name,
              service: service.name,
              address: _address(offsets[(host.id, service.name)]!),
              port: service.port ?? 0,
            ),
      ],
      dnsUpstream: _dnsUpstream,
    );

    for (final (host, services) in hosts) {
      await _store.saveVpnAddresses(host.id, [
        for (final service in services) '${service.name}=${_address(offsets[(host.id, service.name)]!)}',
      ]);
    }
    _names = {for (final a in event.addresses) (host: a.host, service: a.service): a.name};
    return event.port;
  }
}

/// The dotted address of [offset] in 198.18.0.0/16.
String _address(int offset) => '198.18.${offset >> 8}.${offset & 0xff}';

/// The stored `<service>=<address>` entries as service to offset. Entries that do not parse, or whose
/// address is outside the range services get, are skipped, so those services get a new address.
Map<String, int> _parse(List<String> entries) {
  final out = <String, int>{};
  for (final entry in entries) {
    final at = entry.lastIndexOf('=');
    if (at <= 0) continue;
    final parts = entry.substring(at + 1).split('.');
    if (parts.length != 4 || parts[0] != '198' || parts[1] != '18') continue;
    final high = int.tryParse(parts[2]);
    final low = int.tryParse(parts[3]);
    if (high == null || low == null || high < 0 || high > 255 || low < 0 || low > 255) continue;
    final offset = (high << 8) | low;
    if (offset < _firstOffset) continue;
    out[entry.substring(0, at)] = offset;
  }
  return out;
}
