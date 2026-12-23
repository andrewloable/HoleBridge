// The app's side of host identity and PINs (docs/designs/identity-pinning.md, docs/designs/pin.md): what is saved and
// sent, and the two cards on the host's screen.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app_controller.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/keys/fingerprint.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/host_screen.dart';
import 'package:material_ui/material_ui.dart';

import 'helpers/fake_engine_host.dart';

class _MemoryBackend implements SecureBackend {
  final Map<String, String> _entries = {};

  @override
  Future<String?> read(String k) async => _entries[k];

  @override
  Future<void> write(String k, String v) async => _entries[k] = v;

  @override
  Future<void> delete(String k) async => _entries.remove(k);
}

final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
final _identities = (jsonDecode(File('../spec/vectors/identity.json').readAsStringSync()) as List)
    .cast<Map<String, dynamic>>();
final _known = _identities[0]['publicKey'] as String;
final _other = _identities[1]['publicKey'] as String;

typedef _App = ({FakeEngineHost host, HostStore store, AppController controller, String id});

/// A controller with one saved host, Home, over an engine that answers each request with [answer], ok by default.
/// [pinned] is the identity saved for the host.
Future<_App> _app({
  IpcReply? Function(IpcRequest request, FakeEngineHost host)? answer,
  String pinned = '',
}) async {
  final store = HostStore(_MemoryBackend());
  final added = await store.addHost(name: 'Home', key: '7KQM4X9TR', appKey: _appKey);
  await store.saveIdentity(added.id, pinned);
  final host = FakeEngineHost();
  addTearDown(host.close);
  host.onRequest = (request) =>
      host.deliver(encode(answer?.call(request, host) ?? IpcReply(id: request.id, ok: true, route: 'lan')));
  final controller = AppController(host, store);
  addTearDown(controller.dispose);
  await controller.start();
  return (host: host, store: store, controller: controller, id: added.id);
}

/// An engine whose host refuses every connect that does not carry [identity] and [pin].
IpcReply? Function(IpcRequest, FakeEngineHost) _wants({String identity = '', String pin = ''}) => (request, host) {
  if (request is! ConnectRequest) return null;
  if (request.identity != identity) {
    host.deliver(encode(IdentityEvent(host: request.host, identity: identity, trusted: false)));
    return IpcReply(id: request.id, ok: false, code: 'HB-IDENTITY-CHANGED');
  }
  if (request.pin == pin) return null;
  final wrong = request.pin.isNotEmpty;
  host.deliver(encode(PinEvent(host: request.host, wrong: wrong, wait: wrong ? 60 : 0)));
  return IpcReply(id: request.id, ok: false, code: wrong ? 'HB-PIN-WRONG' : 'HB-PIN-REQUIRED');
};

Future<void> _pump(WidgetTester tester, _App app) async {
  tester.view.physicalSize = const Size(400, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(home: HostScreen(controller: app.controller, store: app.store, hostId: app.id)),
  );
  await tester.pumpAndSettle();
}

void main() {
  test('the fingerprint is the one of identity.json', () {
    for (final v in _identities) {
      expect(fingerprint(v['publicKey'] as String), v['fingerprint']);
    }
  });

  test('an identity proved on first contact is saved, shown and sent with the next connect', () async {
    final app = await _app();
    app.host.deliver(encode(IdentityEvent(host: 'Home', identity: _known, trusted: true)));
    await pumpEventQueue();

    expect(app.controller.view(app.id).identity, _known);
    expect(await app.store.identity(app.id), _known);
    await app.controller.connect(app.id);
    expect(app.host.requestsOf<ConnectRequest>().single.identity, _known);
  });

  test('a refused server changes nothing that is saved until the user trusts it', () async {
    final app = await _app(answer: _wants(identity: _other), pinned: _known);
    await app.controller.connect(app.id);
    await pumpEventQueue();

    expect(app.controller.view(app.id).refusedIdentity, _other);
    expect(app.controller.view(app.id).lastErrorCode, 'HB-IDENTITY-CHANGED');
    expect(await app.store.identity(app.id), _known);

    await app.controller.trustIdentity(app.id);
    expect(await app.store.identity(app.id), _other);
    expect(app.host.requestsOf<ConnectRequest>().last.identity, _other);
    expect(app.controller.view(app.id).refusedIdentity, isNull);
    expect(app.controller.view(app.id).lastErrorCode, isNull);
  });

  test('a server that proved no identity cannot be trusted', () async {
    final app = await _app(pinned: _known);
    app.host.deliver(encode(const IdentityEvent(host: 'Home', identity: '', trusted: false)));
    await pumpEventQueue();

    await app.controller.trustIdentity(app.id);
    expect(await app.store.identity(app.id), _known);
    expect(app.host.requestsOf<ConnectRequest>(), isEmpty);
  });

  test('addTypedKey saves a host that wants a PIN, with its identity, and asks for the PIN', () async {
    final app = await _app(
      answer: (request, host) {
        if (request is ConnectRequest && request.pin.isEmpty) {
          host.deliver(encode(IdentityEvent(host: request.host, identity: _known, trusted: true)));
        }
        return _wants(identity: request is ConnectRequest ? request.identity : '', pin: '48219037')(request, host);
      },
    );
    final id = await app.controller.addTypedKey('pqr-stv-wxy');

    expect(id, isNotNull);
    expect(await app.store.identity(id!), _known);
    expect(app.controller.view(id).pinPrompt, (wrong: false, wait: 0));

    await app.controller.submitPin(id, '48219037');
    expect(app.controller.view(id).pinPrompt, isNull);
    expect(app.controller.view(id).route, 'lan');
    expect(app.host.requestsOf<ConnectRequest>().last.identity, _known);
  });

  testWidgets('the warning shows both fingerprints, and Stop, which has the focus, trusts nothing', (tester) async {
    final app = await _app(answer: _wants(identity: _other), pinned: _known);
    await _pump(tester, app);

    expect(find.text('This is not the server you used before'), findsOneWidget);
    expect(find.text('Before: AS3N-N9TM-CD3M-R0M5'), findsOneWidget);
    expect(find.text('Now: NY12-JP7J-TXDF-Q4FR'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Stop'), findsNothing);
    expect(app.host.requests.last, isA<CloseRequest>());
    expect(await app.store.identity(app.id), _known);
  });

  testWidgets('Trust the new server pins it and connects', (tester) async {
    final app = await _app(answer: _wants(identity: _other), pinned: _known);
    await _pump(tester, app);

    await tester.tap(find.text('Trust the new server'));
    await tester.pumpAndSettle();
    expect(find.text('Trust the new server'), findsNothing);
    expect(find.text('Server identity: NY12-JP7J-TXDF-Q4FR'), findsOneWidget);
    expect(find.text('LAN'), findsOneWidget);
  });

  testWidgets('a server with no identity offers Stop only', (tester) async {
    final app = await _app(pinned: _known);
    await _pump(tester, app);
    app.host.deliver(encode(const IdentityEvent(host: 'Home', identity: '', trusted: false)));
    await tester.pumpAndSettle();

    expect(find.text('Stop'), findsOneWidget);
    expect(find.text('Trust the new server'), findsNothing);
  });

  testWidgets('the PIN card takes 8 digits, says how long to wait after a wrong one, and connects', (tester) async {
    final app = await _app(answer: _wants(pin: '48219037'));
    await _pump(tester, app);
    expect(find.text('This server wants a PIN'), findsOneWidget);

    Future<void> type(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
    }

    await type('4821 903');
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Connect')).onPressed, isNull);

    await type('1111 1111');
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(find.textContaining('refused the PIN'), findsOneWidget);
    expect(find.textContaining('Try again in 60 seconds'), findsOneWidget);

    await type('4821 9037');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('This server wants a PIN'), findsNothing);
    expect(await app.store.keyPin(app.id), '48219037');
    expect(app.host.requestsOf<ConnectRequest>().last.pin, '48219037');
  });
}
