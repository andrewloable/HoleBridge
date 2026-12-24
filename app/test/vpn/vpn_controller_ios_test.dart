// VPN mode on iOS (docs/architecture.md, VPN mode, iOS): the packet tunnel extension runs the engine, and the app talks to
// that one while VPN mode is on. The app's own engine is a FakeEngineHost. The mock "holebridge/vpn" channel plays
// VpnBridge.swift and the extension behind it, whose messages EngineLink.swift describes.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app_controller.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/vpn/tunnel_engine.dart';
import 'package:holebridge/src/vpn/vpn_controller.dart';

import '../helpers/fake_engine_host.dart';

class _MemoryBackend implements SecureBackend {
  final Map<String, String> _entries = {};

  @override
  Future<String?> read(String k) async => _entries[k];

  @override
  Future<void> write(String k, String v) async => _entries[k] = v;

  @override
  Future<void> delete(String k) async => _entries.remove(k);
}

// Test values only (docs/security.md).
final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
const _channel = MethodChannel('holebridge/vpn');
const _dns = ['127.0.0.1:45353'];

/// The extension: its engine answers a connect with the host's services, and vpn.start with a vpn event.
class _Extension {
  bool running = false;
  bool installed = false;

  /// The token of the listener, 0 for none. Changing it is what the extension does when the app has to attach again.
  int token = 0;
  int _attaches = 0;
  int _batch = 0;
  List<Uint8List> _unread = [];
  final List<Uint8List> _waiting = [];
  Completer<Uint8List>? _poll;

  /// True to lose the next poll reply that has frames, as iOS does when the app sleeps.
  bool loseNext = false;

  final List<IpcRequest> requests = [];

  Iterable<T> requestsOf<T extends IpcRequest>() => requests.whereType<T>();

  static Uint8List _u32(int n) => Uint8List(4)..buffer.asByteData().setUint32(0, n);

  Future<Uint8List> message(Uint8List data) {
    if (!running) throw PlatformException(code: 'tunnel', message: 'the tunnel does not run');
    if (data[0] == 1) {
      end();
      token = ++_attaches;
      return Future.value(_u32(token));
    }
    if (token == 0 || data.buffer.asByteData(data.offsetInBytes).getUint32(1) != token) {
      return Future.value(Uint8List(1));
    }
    if (data[0] == 2) {
      _answer(decode(data.sublist(5)) as IpcRequest);
      return Future.value(Uint8List.fromList([1]));
    }
    if (data.buffer.asByteData(data.offsetInBytes).getUint32(5) == _batch) _unread = [];
    final poll = _poll = Completer<Uint8List>();
    _deliver();
    return poll.future;
  }

  /// The app has to attach again.
  void end() {
    token = 0;
    _batch = 0;
    _unread = [];
    _waiting.clear();
    _poll?.complete(Uint8List(1));
    _poll = null;
  }

  void emit(IpcMessage message) {
    _waiting.add(encode(message));
    _deliver();
  }

  void _deliver() {
    final poll = _poll;
    if (poll == null || (_unread.isEmpty && _waiting.isEmpty)) return;
    if (_unread.isEmpty) {
      _batch++;
      _unread = [..._waiting];
      _waiting.clear();
    }
    _poll = null;
    if (loseNext) {
      loseNext = false;
      return;
    }
    final reply = BytesBuilder()
      ..addByte(1)
      ..add(_u32(_batch));
    for (final frame in _unread) {
      reply
        ..add(_u32(frame.length))
        ..add(frame);
    }
    poll.complete(reply.toBytes());
  }

  void _answer(IpcRequest request) {
    requests.add(request);
    switch (request) {
      case ConnectRequest(:final host):
        final service = host == 'Office'
            ? const ServiceEntry(name: 'ssh', kind: 3)
            : const ServiceEntry(name: 'jellyfin', kind: 1, origins: ['https://Jellyfin.example:8096', 'http://192.0.2.7']);
        emit(
          IpcReply(
            id: request.id,
            ok: true,
            route: 'direct',
            services: [service],
            ports: [PortBinding(service: service.name, port: 20000)],
          ),
        );
      case VpnStartRequest(:final services):
        emit(IpcReply(id: request.id, ok: true));
        emit(
          VpnEvent(
            port: 41000,
            addresses: [
              for (final s in services)
                VpnAddress(host: s.host, service: s.service, address: s.address, name: '${s.service}.internal'),
            ],
          ),
        );
      default:
        emit(IpcReply(id: request.id, ok: true));
    }
  }
}

class _World {
  _World._(this.store, this.own, this.host, this.controller, this.vpn);

  final HostStore store;
  final FakeEngineHost own;
  final TunnelEngineHost host;
  final AppController controller;
  final VpnController vpn;
  final _Extension extension = _Extension();

  /// The channel calls but the messages, in order.
  final List<String> log = [];

  /// How often the app's own engine had stopped when the tunnel was started last.
  int ownStops = 0;

  /// True to let the next start fail.
  bool failStart = false;

  /// The arguments of the last save.
  Map<Object?, Object?> saved = const {};

  /// The requests saved for a start without the app.
  List<IpcRequest> get savedRequests => [
    for (final frame in saved['frames']! as List<Object?>) decode(frame! as Uint8List) as IpcRequest,
  ];

  static Future<_World> create() async {
    final store = HostStore(_MemoryBackend());
    final living = await store.addHost(name: 'Living Room', key: '7KQM4X9TR', appKey: _appKey);
    final office = await store.addHost(name: 'Office', key: 'HJKMNPQRS', appKey: _appKey);
    // The app reached both hosts in an earlier run.
    await store.saveServices(living.id, ['jellyfin']);
    await store.saveServiceOrigins(living.id, {
      'jellyfin': ['https://Jellyfin.example:8096', 'http://192.0.2.7', 'not an origin'],
    });
    await store.saveServices(office.id, ['ssh']);
    final own = FakeEngineHost();
    own.onRequest = (request) => own.deliver(encode(IpcReply(id: request.id, ok: true)));
    final host = TunnelEngineHost(own, _channel);
    final controller = AppController(host, store);
    final world = _World._(store, own, host, controller, VpnController(controller, store, _channel, tunnel: host));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, world._call);
    addTearDown(() {
      world.vpn.dispose();
      controller.dispose();
      messenger.setMockMethodCallHandler(_channel, null);
    });
    await controller.start();
    return world;
  }

  Future<Object?> _call(MethodCall call) async {
    if (call.method == 'message') return extension.message(call.arguments as Uint8List);
    log.add(call.method);
    switch (call.method) {
      case 'prepare':
        return extension.installed = true;
      case 'dnsServers':
        return _dns;
      case 'save':
        saved = call.arguments as Map<Object?, Object?>;
      case 'start':
        ownStops = own.calls.where((call) => call == 'stop').length;
        if (failStart) throw PlatformException(code: 'vpn', message: 'not connected');
        extension.running = true;
      case 'stop':
        extension
          ..running = false
          ..end();
      case 'status':
        return {'consent': extension.installed, 'running': extension.running};
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('enable() installs the tunnel once, saves what it needs to start alone, and starts it', () async {
    final world = await _World.create();

    await world.vpn.enable();
    await world.vpn.enable();
    await pumpEventQueue();

    expect(world.vpn.enabled, isTrue);
    expect(world.log.where((call) => call == 'prepare' || call == 'start'), ['prepare', 'start']);
    expect(world.log.indexOf('save'), lessThan(world.log.indexOf('start')), reason: 'the extension reads it when it starts');
    final connects = world.savedRequests.whereType<ConnectRequest>().toList();
    expect([for (final c in connects) (c.host, c.key)], [('Living Room', '7KQM4X9TR'), ('Office', 'HJKMNPQRS')]);
    expect(connects.first.appKey, _appKey);
    final start = world.savedRequests.last as VpnStartRequest;
    expect([for (final s in start.services) '${s.host}/${s.service} ${s.address}'], [
      'Living Room/jellyfin 198.18.0.2',
      'Office/ssh 198.18.0.3',
    ]);
    expect(start.dnsUpstream, _dns);
    expect(world.savedRequests.map((r) => r.id).toSet(), hasLength(3));
    expect(world.savedRequests.map((r) => r.id), everyElement(greaterThan(0x7fffffff)), reason: 'no id of the app');
    expect(world.saved['domains'], ['jellyfin.example'], reason: 'names only, not addresses');
  });

  test('while VPN mode is on the hosts are connected by the extension, not by the app', () async {
    final world = await _World.create();
    await world.vpn.enable();
    await pumpEventQueue();

    expect(world.ownStops, 1, reason: 'the tunnel\'s engine binds the same local ports');
    expect(world.own.calls.where((call) => call == 'start'), hasLength(1));
    expect(world.own.requestsOf<ConnectRequest>(), isEmpty);
    expect(world.extension.requestsOf<ConnectRequest>().map((c) => c.host).toSet(), {'Living Room', 'Office'});
    final office = world.controller.hosts.last;
    await world.controller.reconnect(office.id);
    expect(world.own.requestsOf<ConnectRequest>(), isEmpty);
    expect(world.extension.requestsOf<CloseRequest>().single.host, 'Office');
    expect(world.vpn.names[(host: 'Office', service: 'ssh')], 'ssh.internal');
  });

  test('the state of a host comes from the replies of the extension, also after a lost one', () async {
    final world = await _World.create();
    await world.vpn.enable();
    await pumpEventQueue();
    final office = world.controller.hosts.last.id;
    expect(world.controller.view(office).route, 'direct');

    world.extension.emit(const RouteEvent(host: 'Office', route: 'looking'));
    await pumpEventQueue();
    expect(world.controller.view(office).route, 'looking');

    // iOS may drop a reply while the app sleeps. The app asks again when it is back, and gets the same frames.
    world.extension.loseNext = true;
    world.extension.emit(const RouteEvent(host: 'Office', route: 'lan'));
    await pumpEventQueue();
    expect(world.controller.view(office).route, 'looking');
    await world.host.suspend();
    await world.host.resume();
    await pumpEventQueue();
    expect(world.controller.view(office).route, 'lan');
    expect(world.own.calls, isNot(contains('suspend')));
    expect(world.own.calls, isNot(contains('resume')));
  });

  test('disable() stops the tunnel and gives the hosts back to the app\'s own engine', () async {
    final world = await _World.create();
    await world.vpn.enable();
    await world.vpn.disable();

    expect(world.vpn.enabled, isFalse);
    expect(world.log.last, 'stop');
    expect(world.own.calls.last, 'start');
    await world.controller.connect(world.controller.hosts.first.id);
    expect(world.own.requestsOf<ConnectRequest>().single.host, 'Living Room');
  });

  test('an app opened while the tunnel runs takes it over, and follows its end', () async {
    final world = await _World.create();
    world.extension
      ..installed = true
      ..running = true;

    await world.vpn.sync();
    expect(world.vpn.enabled, isTrue);
    expect(world.log, isNot(contains('prepare')));
    expect(world.log, isNot(contains('start')));
    expect(world.extension.requestsOf<VpnStartRequest>(), isNotEmpty);

    world.extension
      ..running = false
      ..end();
    await pumpEventQueue();
    expect(world.vpn.enabled, isFalse, reason: 'the tunnel no longer answers');
    expect(world.own.calls.last, 'start');
    await world.vpn.sync();
    expect(world.vpn.enabled, isFalse);
  });

  test('an extension that lost the app is attached again', () async {
    final world = await _World.create();
    await world.vpn.enable();
    await pumpEventQueue();
    final before = world.extension.token;

    world.extension.end();
    await pumpEventQueue();

    expect(world.extension.token, before + 1);
    expect(world.vpn.enabled, isTrue);
    expect(world.own.calls.where((call) => call == 'start'), hasLength(1));
    expect(
      [for (final host in world.controller.hosts) world.controller.view(host.id).route],
      ['direct', 'direct'],
      reason: 'the app asks again how the hosts are reached',
    );
  });

  test('a change is saved for the next start without the app, with VPN mode on or off', () async {
    final world = await _World.create();
    await world.vpn.enable();
    await pumpEventQueue();
    final saves = world.log.where((call) => call == 'save').length;

    world.extension.emit(
      const ServicesEvent(
        host: 'Office',
        list: [ServiceEntry(name: 'ssh', kind: 3), ServiceEntry(name: 'web', kind: 1, origins: ['https://office.example'])],
        ports: [],
      ),
    );
    await pumpEventQueue();
    expect(world.log.where((call) => call == 'save').length, greaterThan(saves));
    expect((world.savedRequests.last as VpnStartRequest).services, hasLength(3));
    expect(world.saved['domains'], ['jellyfin.example', 'office.example']);

    await world.vpn.disable();
    await world.controller.removeHost(world.controller.hosts.last.id);
    await pumpEventQueue();
    expect(world.savedRequests.whereType<ConnectRequest>().map((c) => c.host), ['Living Room']);
    final last = world.log.where((call) => call == 'save').length;
    world.controller.notifyListeners();
    await pumpEventQueue();
    expect(world.log.where((call) => call == 'save').length, last, reason: 'nothing changed');
  });

  test('a tunnel that does not start leaves the app with its own engine', () async {
    final world = await _World.create();
    world.failStart = true;
    await expectLater(world.vpn.enable(), throwsA(isA<PlatformException>()));
    expect(world.vpn.enabled, isFalse);
    expect(world.own.calls.last, 'start');
    await world.controller.connect(world.controller.hosts.first.id);
    expect(world.own.requestsOf<ConnectRequest>(), hasLength(1));
  });

  test('nothing is saved before the user has turned VPN mode on once', () async {
    final world = await _World.create();
    await world.vpn.sync();
    await world.controller.connect(world.controller.hosts.first.id);
    await pumpEventQueue();
    expect(world.log, ['status']);
  });
}
