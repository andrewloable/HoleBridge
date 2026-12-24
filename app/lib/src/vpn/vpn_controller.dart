// VPN mode in Dart (docs/architecture.md#vpn-mode-android-and-ios, spec/ipc.md vpn.start, vpn.stop and the
// vpn event): asks for consent on the "holebridge/vpn" channel, sends vpn.start through the AppController,
// and starts the VpnService with the engine's SOCKS5 front port. On iOS it starts the packet tunnel extension instead,
// which has an engine of its own (tunnel_engine.dart).
import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../engine/ipc_codec.dart';
import '../engine/lifecycle.dart';
import '../store/host_store.dart';
import 'tunnel_engine.dart';
import 'vpn_mode_control.dart';

/// The platform's side of VPN mode: VpnChannel.kt on Android, VpnBridge.swift on iOS.
const vpnChannel = MethodChannel('holebridge/vpn');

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
///
/// With a [TunnelEngineHost], which only iOS has, the VPN's engine is not the app's. Turning VPN mode on moves the app's
/// line to that engine and turning it off moves it back; what the VPN needs to start without the app is saved on each
/// change ([_save]).
class VpnController extends ChangeNotifier implements VpnModeControl, VpnState {
  VpnController(this._controller, this._store, this._channel, {this._tunnel}) {
    _controller.addListener(_onControllerChange);
  }

  final AppController _controller;
  final HostStore _store;
  final MethodChannel _channel;
  final TunnelEngineHost? _tunnel;

  bool _enabled = false;
  bool _disposed = false;
  Map<({String host, String service}), String> _names = const {};

  /// Where the engine forwards the other DNS queries, as the channel gave it.
  List<String> _dnsUpstream = const [];

  /// The host name, name and origins of each service of the last vpn.start, to tell whether they changed: the
  /// engine answers DNS for the hostnames of the origins too. And whether the engine had reached the host, so that an
  /// engine that starts anew is asked for all of them again.
  Set<(String, String, String, bool)> _sent = const {};

  /// Whether the user has allowed the VPN, so there is one to save for. Only iOS uses it.
  bool _installed = false;

  /// What [_save] saved last, to tell whether it changed. It holds keys.
  String? _saved;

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
    if (_tunnel != null) {
      _installed = true;
      await _save();
      await _tunnel.stop(); // the tunnel's engine binds the same local ports
      try {
        await _channel.invokeMethod<void>('start');
      } catch (_) {
        await _moveTo(tunnel: false);
        rethrow;
      }
      return _moveTo(tunnel: true);
    }
    _port = await _start();
    await _channel.invokeMethod<void>('start', {'socksPort': _port});
    _setEnabled(true);
  });

  /// Stops the channel and sends vpn.stop.
  @override
  Future<void> disable() => _serial(() async {
    if (!_enabled) return;
    await _channel.invokeMethod<void>('stop');
    if (_tunnel != null) return _moveTo(tunnel: false);
    _setEnabled(false);
    await _controller.stopVpn();
  });

  /// Asks the channel whether the VPN runs, and follows it. A VPN that runs since before the app was opened
  /// turns VPN mode on, without asking for consent; one that the system or another VPN app ended turns it off.
  Future<void> sync() => _serial(() async {
    final status = await _channel.invokeMapMethod<String, bool>('status');
    final running = status?['running'] ?? false;
    if (_tunnel != null) {
      _installed = status?['consent'] ?? false;
      if (_installed) _dnsUpstream = await _channel.invokeListMethod<String>('dnsServers') ?? const [];
      if (running != _enabled) await _moveTo(tunnel: running);
      return;
    }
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

  /// Moves the app to the engine of the tunnel, or back to its own (TunnelEngineHost). The hosts keep their sessions in
  /// the tunnel's engine; the app's own starts with none, and connects a host when the user opens it.
  Future<void> _moveTo({required bool tunnel}) async {
    _tunnel!.inTunnel = tunnel;
    await _controller.restartEngine();
    _setEnabled(_tunnel.inTunnel);
    if (_enabled) _port = await _start();
  }

  /// Saves what the iOS tunnel needs to start without the app, when it changed: the requests for its engine, and the
  /// hostnames in the services' origins, which it has to ask iOS for.
  Future<void> _save() async {
    final hosts = await _services();
    final frames = await _controller.startFrames(services: (await _plan(hosts)).services, dnsUpstream: _dnsUpstream);
    final domains = {
      for (final (_, services) in hosts)
        for (final service in services) ...service.origins.map(_hostname).nonNulls,
    }.toList();
    final saved = jsonEncode([frames, domains]);
    if (saved == _saved) return;
    await _channel.invokeMethod<void>('save', {'frames': frames, 'domains': domains});
    _saved = saved;
  }

  /// Re-sends vpn.start when VPN mode is on and the hosts' services changed. A failure cannot reach a
  /// caller, so it is reported through FlutterError, as the engine lifecycle does.
  void _onControllerChange() {
    if (!_enabled && !_installed) return;
    _serial(() async {
      // The tunnel ended, and the app has its own engine again.
      if (_enabled && _tunnel != null && !_tunnel.inTunnel) _setEnabled(false);
      if (_enabled && !setEquals(_known(await _services()), _sent)) {
        final port = await _start();
        if (port != _port) {
          _port = port;
          // The iOS tunnel follows its engine's port by itself.
          if (_tunnel == null) await _channel.invokeMethod<void>('start', {'socksPort': port});
        }
      }
      if (_installed) await _save();
    }).catchError((Object error, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: 'vpn mode'));
    });
  }

  /// The hosts whose services VPN mode names, in store order. On Android these are the ones the engine has reached. The
  /// iOS tunnel can start before any is reached, so there they are all whose services the app knows from before.
  Future<List<(Host, List<ServiceView>)>> _services() async => [
    for (final host in await _store.hosts())
      if (_controller.view(host.id) case final view when view.live || (_tunnel != null && view.services.isNotEmpty))
        (host, view.services),
  ];

  Set<(String, String, String, bool)> _known(List<(Host, List<ServiceView>)> hosts) => {
    for (final (host, services) in hosts)
      for (final s in services) (host.name, s.name, s.origins.join('\n'), _controller.view(host.id).live),
  };

  /// Gives every service its address, sends vpn.start, saves the addresses and names, and returns the
  /// front port of the vpn event.
  Future<int> _start() async {
    final hosts = await _services();
    // Set before the request: a refusal notifies this listener, which must not send the same request again.
    _sent = _known(hosts);
    // The hosts the app has not reached yet. Their services come with an event, which sends vpn.start again.
    for (final host in await _store.hosts()) {
      unawaited(_controller.connect(host.id).catchError((Object _) {})); // vpn.start below reports an engine that is down
    }

    final plan = await _plan(hosts);
    final event = await _controller.startVpn(services: plan.services, dnsUpstream: _dnsUpstream);
    for (final MapEntry(key: id, value: addresses) in plan.addresses.entries) {
      await _store.saveVpnAddresses(id, addresses);
    }
    _names = {for (final a in event.addresses) (host: a.host, service: a.service): a.name};
    return event.port;
  }

  /// The services of [hosts] with their addresses, as vpn.start takes them, and the addresses to save, by host id.
  Future<({List<VpnService> services, Map<String, List<String>> addresses})> _plan(
    List<(Host, List<ServiceView>)> hosts,
  ) async {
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

    String address(Host host, ServiceView service) => _address(offsets[(host.id, service.name)]!);
    return (
      services: [
        for (final (host, services) in hosts)
          for (final service in services)
            VpnService(
              host: host.name,
              service: service.name,
              address: address(host, service),
              port: service.port ?? 0,
            ),
      ],
      addresses: {
        for (final (host, services) in hosts)
          host.id: [for (final service in services) '${service.name}=${address(host, service)}'],
      },
    );
  }
}

/// The hostname in [origin], such as "https://jellyfin.example:8096", or null when it has none.
String? _hostname(String origin) {
  final host = Uri.tryParse(origin)?.host ?? '';
  return host.isEmpty || InternetAddress.tryParse(host) != null ? null : host.toLowerCase();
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
