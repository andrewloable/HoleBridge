// Tests of VpnController (HoleBridge-hb5.5.8): consent, vpn.start with every host's services and their
// addresses, the channel start with the SOCKS5 front port, saved addresses and names, vpn.stop, and a
// re-sent vpn.start when the services change. The engine is a FakeEngineHost under a real AppController,
// which owns every engine request (orchestrator decision 2026-10-09). The channel is a mock "holebridge/vpn".
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app_controller.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/vpn/vpn_controller.dart';
import 'package:holebridge/src/vpn/vpn_mode_control.dart';

import '../helpers/fake_engine_host.dart';

/// An in-memory SecureBackend, as the one in test/store/host_store_test.dart is.
class _MemoryBackend implements SecureBackend {
  final Map<String, String> _entries = {};

  @override
  Future<String?> read(String k) async => _entries[k];

  @override
  Future<void> write(String k, String v) async {
    _entries[k] = v;
  }

  @override
  Future<void> delete(String k) async {
    _entries.remove(k);
  }
}

// Test values only (docs/security.md).
final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
const _keyLiving = '7KQM4X9TR';
const _keyOffice = 'HJKMNPQRS';

/// The port of the engine's SOCKS5 front in the fake vpn event.
const _frontPort = 41000;

/// The device's DNS servers the mock channel reports (documentation addresses, RFC 5737).
const _dns = ['192.0.2.53', '192.0.2.54'];

const _channel = MethodChannel('holebridge/vpn');

/// The host label of a VPN name, as spec/ipc.md point 7 builds it.
String _label(String host) =>
    host.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');

/// One test's world: a store with two hosts, a fake engine that answers vpn.start with a vpn event the way
/// the engine does, a started AppController, and a mock channel. [log] holds the channel calls
/// (`channel:<method>`) and the engine requests (`engine:<type>`) in the order they happened.
class _World {
  _World._(this.store, this.engine, this.controller, this.livingId, this.officeId);

  final HostStore store;
  final FakeEngineHost engine;
  final AppController controller;
  final String livingId;
  final String officeId;

  final List<String> log = [];
  final List<MethodCall> calls = [];

  /// What prepare answers: true for consent given, false for refused.
  bool consent = true;

  /// What the channel's status says of the VPN service.
  bool running = false;

  /// Whether the engine refuses vpn.start.
  bool refuseVpn = false;

  /// With [officeCached], Office's ssh service is known from an earlier run of the app.
  static Future<_World> create({bool officeCached = false}) async {
    final store = HostStore(_MemoryBackend());
    final living = await store.addHost(name: 'Living Room', key: _keyLiving, appKey: _appKey);
    final office = await store.addHost(name: 'Office', key: _keyOffice, appKey: _appKey);
    if (officeCached) await store.saveServices(office.id, ['ssh']);
    final engine = FakeEngineHost();
    addTearDown(engine.close);
    final controller = AppController(engine, store);
    final world = _World._(store, engine, controller, living.id, office.id);

    engine.onRequest = (request) {
      if (request is ConnectRequest) {
        // Still looking for the host: its services come with an event, or never.
        return engine.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-LOOKUP-TIMEOUT')));
      }
      world.log.add('engine:${request.runtimeType}');
      if (request is VpnStartRequest && world.refuseVpn) {
        return engine.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-USAGE')));
      }
      engine.deliver(encode(IpcReply(id: request.id, ok: true)));
      if (request is VpnStartRequest) {
        engine.deliver(
          encode(
            VpnEvent(
              port: _frontPort,
              addresses: [
                for (final s in request.services)
                  VpnAddress(
                    host: s.host,
                    service: s.service,
                    address: s.address,
                    name: '${s.service}.${_label(s.host)}.internal',
                  ),
              ],
            ),
          ),
        );
      }
    };

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      world.log.add('channel:${call.method}');
      world.calls.add(call);
      switch (call.method) {
        case 'prepare':
          return world.consent;
        case 'dnsServers':
          return _dns;
        case 'status':
          return {'consent': world.consent, 'running': world.running};
        default:
          return null;
      }
    });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        null,
      ),
    );

    addTearDown(controller.dispose);
    await controller.start();
    return world;
  }

  /// Delivers a services event for [host], as the engine sends after a handshake, and lets it apply.
  Future<void> services(String host, List<ServiceEntry> list, List<PortBinding> ports) async {
    engine.deliver(encode(ServicesEvent(host: host, list: list, ports: ports)));
    await pumpEventQueue();
  }

  /// The two hosts' services: Living Room has jellyfin (tcp, bound on 18096); Office has ssh (tcp, bound on
  /// 12222) and game (udp, no TCP listener, so port 0).
  Future<void> twoHosts() async {
    await services('Living Room', const [ServiceEntry(name: 'jellyfin', kind: 3)], const [
      PortBinding(service: 'jellyfin', port: 18096),
    ]);
    await services('Office', const [ServiceEntry(name: 'ssh', kind: 3), ServiceEntry(name: 'game', kind: 4)], const [
      PortBinding(service: 'ssh', port: 12222),
    ]);
  }

  VpnController vpn() {
    final vpn = VpnController(controller, store, _channel);
    addTearDown(vpn.dispose);
    return vpn;
  }

  List<MethodCall> callsOf(String method) => [for (final call in calls) if (call.method == method) call];
}

/// The services of a vpn.start request as "host/service address port" lines, in the order sent.
List<String> _lines(VpnStartRequest request) => [
  for (final s in request.services) '${s.host}/${s.service} ${s.address} ${s.port}',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VpnController', () {
    test('is the VpnModeControl the settings screen takes, and starts off', () async {
      final world = await _World.create();
      final VpnModeControl control = world.vpn();

      expect(control.enabled, isFalse);
    });

    test('enable() asks for consent first; a refusal leaves VPN mode off and sends nothing', () async {
      final world = await _World.create();
      await world.twoHosts();
      world.consent = false;
      final vpn = world.vpn();

      await vpn.enable();

      expect(world.log.first, 'channel:prepare', reason: 'consent comes before anything else');
      expect(vpn.enabled, isFalse, reason: 'a refusal leaves VPN mode off');
      expect(world.engine.requestsOf<VpnStartRequest>(), isEmpty, reason: 'no vpn.start without consent');
      expect(world.callsOf('start'), isEmpty, reason: 'the VpnService does not start');
    });

    test(
      'enable() sends vpn.start with every host\'s services, their addresses and the DNS servers, then starts '
      'the channel with the front port',
      () async {
        final world = await _World.create();
        await world.twoHosts();
        // jellyfin already has an address. Office holds an entry for a service it no longer has.
        await world.store.saveVpnAddresses(world.livingId, ['jellyfin=198.18.0.2']);
        await world.store.saveVpnAddresses(world.officeId, ['old=198.18.0.3']);
        final vpn = world.vpn();

        await vpn.enable();

        final start = world.engine.requestsOf<VpnStartRequest>().single;
        expect(_lines(start), [
          'Living Room/jellyfin 198.18.0.2 18096',
          // New addresses: the lowest free ones from 198.18.0.2 up, in host order, then service order. The
          // removed service's 198.18.0.3 is free again.
          'Office/ssh 198.18.0.3 12222',
          'Office/game 198.18.0.4 0',
        ]);
        expect(start.dnsUpstream, _dns, reason: 'the DNS servers the channel reports');
        expect(
          world.log,
          containsAllInOrder(['channel:prepare', 'engine:VpnStartRequest', 'channel:start']),
          reason: 'consent, then vpn.start, then the VpnService',
        );
        expect(world.callsOf('start').single.arguments, {'socksPort': _frontPort});
        expect(vpn.enabled, isTrue);
      },
    );

    test('enable() saves the addresses, and names gives each service its VPN name', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();

      await vpn.enable();

      expect(await world.store.vpnAddresses(world.livingId), ['jellyfin=198.18.0.2']);
      expect(await world.store.vpnAddresses(world.officeId), ['ssh=198.18.0.3', 'game=198.18.0.4']);
      expect(vpn.names[(host: 'Living Room', service: 'jellyfin')], 'jellyfin.living-room.internal');
      expect(vpn.names[(host: 'Office', service: 'game')], 'game.office.internal');
    });

    // Edge case (HoleBridge-hb5.5.9): a damaged store. The first holder keeps a shared address; an entry
    // that does not parse, or names 198.18.0.1 (the DNS address), gets a new address.
    test('a stored address that is taken, broken or the DNS address is given again', () async {
      final world = await _World.create();
      await world.twoHosts();
      await world.store.saveVpnAddresses(world.livingId, ['jellyfin=198.18.0.9']);
      await world.store.saveVpnAddresses(world.officeId, ['ssh=198.18.0.9', 'game=198.18.0.1']);
      final vpn = world.vpn();

      await vpn.enable();

      expect(_lines(world.engine.requestsOf<VpnStartRequest>().single), [
        'Living Room/jellyfin 198.18.0.9 18096',
        'Office/ssh 198.18.0.2 12222',
        'Office/game 198.18.0.3 0',
      ]);
      await world.store.saveVpnAddresses(world.officeId, ['ssh=not-an-address']);
      await vpn.disable();
      await vpn.enable();
      expect(_lines(world.engine.requestsOf<VpnStartRequest>().last)[1], 'Office/ssh 198.18.0.2 12222');
    });

    test('each service keeps its address when VPN mode starts again', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      await vpn.enable();
      await vpn.disable();

      await vpn.enable();

      final starts = world.engine.requestsOf<VpnStartRequest>().toList();
      expect(starts, hasLength(2));
      expect(_lines(starts[1]), _lines(starts[0]));
    });

    test('disable() stops the channel and sends vpn.stop', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      await vpn.enable();

      await vpn.disable();

      expect(world.engine.requestsOf<VpnStopRequest>(), hasLength(1));
      expect(world.callsOf('stop'), hasLength(1));
      expect(vpn.enabled, isFalse);
    });

    test('sync() takes over a VPN that runs since before the app was opened, without asking for consent', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      world.running = true;

      await vpn.sync();

      expect(vpn.enabled, isTrue);
      expect(world.callsOf('prepare'), isEmpty);
      final start = world.engine.requestsOf<VpnStartRequest>().single;
      expect(start.services, hasLength(3), reason: 'the names of every host stay up');
      expect(start.dnsUpstream, _dns);
      expect(world.callsOf('start').single.arguments, {'socksPort': _frontPort});

      await vpn.sync();
      expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(1), reason: 'a second sync has nothing to do');
    });

    test('sync() turns VPN mode off when the system or another VPN app ended the VPN', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      await vpn.sync();
      expect(world.engine.requestsOf<VpnStopRequest>(), isEmpty, reason: 'off and not running: nothing to do');
      await vpn.enable();

      await vpn.sync();

      expect(vpn.enabled, isFalse);
      expect(world.engine.requestsOf<VpnStopRequest>(), hasLength(1));
      expect(world.callsOf('stop'), isEmpty, reason: 'the service has ended already');
    });

    test('a new service from a services event re-sends vpn.start; the same services send nothing', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      await vpn.enable();

      // The same services again, as a reconnect's handshake reports them: nothing to send.
      await world.services('Living Room', const [ServiceEntry(name: 'jellyfin', kind: 3)], const [
        PortBinding(service: 'jellyfin', port: 18096),
      ]);
      expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(1));

      // A new service on Living Room.
      await world.services(
        'Living Room',
        const [ServiceEntry(name: 'jellyfin', kind: 3), ServiceEntry(name: 'photos', kind: 2)],
        const [PortBinding(service: 'jellyfin', port: 18096), PortBinding(service: 'photos', port: 18080)],
      );
      await pumpEventQueue();

      final starts = world.engine.requestsOf<VpnStartRequest>().toList();
      expect(starts, hasLength(2), reason: 'the new service re-sends vpn.start');
      expect(_lines(starts[1]), [
        'Living Room/jellyfin 198.18.0.2 18096',
        'Living Room/photos 198.18.0.5 18080',
        'Office/ssh 198.18.0.3 12222',
        'Office/game 198.18.0.4 0',
      ]);
      expect(vpn.names[(host: 'Living Room', service: 'photos')], 'photos.living-room.internal');

      // Off: a change sends nothing.
      await vpn.disable();
      await world.services('Office', const [ServiceEntry(name: 'ssh', kind: 3)], const [
        PortBinding(service: 'ssh', port: 12222),
      ]);
      await pumpEventQueue();
      expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(2), reason: 'VPN mode is off');
    });

    test('other origins of the same services re-send vpn.start', () async {
      final world = await _World.create();
      await world.twoHosts();
      await world.vpn().enable();
      for (final origins in const [['https://photos.example'], ['https://photos.example']]) {
        await world.services('Living Room', [ServiceEntry(name: 'jellyfin', kind: 3, origins: origins)], const [
          PortBinding(service: 'jellyfin', port: 18096),
        ]);
        await pumpEventQueue();
        expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(2));
      }
    });

    test('a host that is not up yet is left out and connected, and joins when it reports its services', () async {
      final world = await _World.create(officeCached: true);
      const jellyfin = [ServiceEntry(name: 'jellyfin', kind: 3)];
      const ssh = [ServiceEntry(name: 'ssh', kind: 3)];
      expect(world.controller.view(world.officeId).services, hasLength(1));
      await world.services('Living Room', jellyfin, const [PortBinding(service: 'jellyfin', port: 18096)]);
      final vpn = world.vpn();

      await vpn.enable();
      expect(vpn.enabled, isTrue);
      expect(_lines(world.engine.requestsOf<VpnStartRequest>().single), ['Living Room/jellyfin 198.18.0.2 18096']);
      expect(
        {for (final request in world.engine.requestsOf<ConnectRequest>()) request.host},
        {'Living Room', 'Office'},
      );

      await world.services('Office', ssh, const [PortBinding(service: 'ssh', port: 12222)]);
      await pumpEventQueue();
      expect(_lines(world.engine.requestsOf<VpnStartRequest>().last), [
        'Living Room/jellyfin 198.18.0.2 18096',
        'Office/ssh 198.18.0.3 12222',
      ]);
    });

    test('a refused vpn.start is not sent again until the services change', () async {
      final world = await _World.create();
      await world.twoHosts();
      await world.vpn().enable();
      final errors = <FlutterErrorDetails>[];
      final report = FlutterError.onError;
      FlutterError.onError = errors.add;
      addTearDown(() => FlutterError.onError = report);

      world.refuseVpn = true;
      await world.services('Office', const [ServiceEntry(name: 'ssh', kind: 3)], const []);
      await pumpEventQueue();
      expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(2));
      expect(errors, hasLength(1));

      world.refuseVpn = false;
      await world.services('Office', const [ServiceEntry(name: 'web', kind: 2)], const []);
      await pumpEventQueue();
      expect(world.engine.requestsOf<VpnStartRequest>(), hasLength(3));
    });

    test('after an engine restart the hosts are connected again, and vpn.start follows their services', () async {
      final world = await _World.create();
      await world.twoHosts();
      await world.vpn().enable();
      final connects = world.engine.requestsOf<ConnectRequest>().length;

      await world.controller.restartEngine();
      await pumpEventQueue();
      expect(world.engine.requestsOf<ConnectRequest>(), hasLength(connects + 2));
      expect(world.engine.requestsOf<VpnStartRequest>().last.services, isEmpty);

      await world.twoHosts();
      await pumpEventQueue();
      expect(world.engine.requestsOf<VpnStartRequest>().last.services, hasLength(3));
    });

    test('a renamed host gets its new VPN name, and a removed one leaves', () async {
      final world = await _World.create();
      await world.twoHosts();
      final vpn = world.vpn();
      await vpn.enable();

      await world.controller.renameHost(world.officeId, 'Den');
      await world.services('Den', const [ServiceEntry(name: 'ssh', kind: 3)], const []);
      await pumpEventQueue();
      expect(vpn.names[(host: 'Den', service: 'ssh')], 'ssh.den.internal');
      expect(vpn.names.keys.map((name) => name.host), isNot(contains('Office')));

      await world.controller.removeHost(world.officeId);
      await pumpEventQueue();
      expect(vpn.names.keys.map((name) => name.host).toSet(), {'Living Room'});
    });
  });
}
