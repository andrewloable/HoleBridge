// The TV handoff screen (docs/architecture.md#adding-a-host-to-a-tv-handoff, docs/decisions.md D36): it sends
// handoff.listen, shows the code as a QR code, receives the host, and cancels when it is left. The
// engine is a FakeEngineClient for the handoff requests and events, and a FakeEngineHost behind an
// AppController for the connect that follows a received host.
//
// The last test proves that no line the screen prints, and no text it shows, carries the handoff link, its
// secret or a host key, in the way log_secrets_test.dart does for the add-host flows.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app_controller.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/keys/normalize.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/handoff_tv_screen.dart';

import '../helpers/fake_engine_client.dart';
import '../helpers/fake_engine_host.dart';

/// An in-memory SecureBackend, as the one in test/app_controller_test.dart is.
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

// Test values only (docs/security.md). They look real, so a leak would look like a real leak. The
// application key is 32 bytes.
final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => (i * 37 + 11) & 0xff));
const _hostName = 'Living room';
const _key = '7KQM4X9TR';
// A host the store holds already, under the same key as the one a phone sends.
const _storedName = 'Old name';

String _hex(Uint8List bytes) => [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

final _appKeyHex = _hex(_appKey);

// The handoff link of a TV: https://holebridge.app/h#1.<public key>.<secret>.<port>.<addresses>, where the
// public key is 64 hex digits and the secret 32 (docs/architecture.md). Each secret is a test value. The
// screen is given two links in turn, so the check covers the second one too.
final _publicKeyHex = List.filled(32, 'b3').join();
final _secretHex = List.filled(16, 'c7').join();
final _secretHex2 = List.filled(16, 'd9').join();

String _handoffLink(String secretHex) =>
    'https://holebridge.app/h#1.$_publicKeyHex.$secretHex.49152.192.0.2.10';

final _link = _handoffLink(_secretHex);
final _link2 = _handoffLink(_secretHex2);

String _fragment(String link) => link.substring(link.indexOf('#') + 1);

/// Every secret the flow holds, in each form it takes in text. The check ignores case.
final Map<String, String> _secrets = {
  'the handoff link': _link,
  'the handoff link, fragment': _fragment(_link),
  'the second handoff link': _link2,
  'the second handoff link, fragment': _fragment(_link2),
  'the handoff secret, hex': _secretHex,
  'the second handoff secret, hex': _secretHex2,
  'the host key': _key,
  'the host key with dashes': formatKey(_key),
  'the application key, hex': _appKeyHex,
  'the application key, base64': base64Encode(_appKey),
};

/// The names of the secrets that [text] holds. Empty when it holds none.
List<String> _secretsIn(String text) {
  final lower = text.toLowerCase();
  return [
    for (final entry in _secrets.entries)
      if (lower.contains(entry.value.toLowerCase())) entry.key,
  ];
}

/// Fails for each line or text that holds a secret. The failure names what it holds and never the text.
void _expectNoSecretIn(List<String> texts, {required String where}) {
  for (var i = 0; i < texts.length; i++) {
    final found = _secretsIn(texts[i]);
    expect(
      found,
      isEmpty,
      reason: '$where: line ${i + 1} of ${texts.length} holds ${found.join(', ')}',
    );
  }
}

const _qrKey = Key('handoff-qr-stub');
const _hostScreenKey = Key('host-screen-stub');

/// The engine the AppController talks to. It answers every request ok, as the engine does for a connect
/// that finds its host.
FakeEngineHost _answeringEngine() {
  final engine = FakeEngineHost();
  engine.onRequest = (request) => engine.deliver(encode(IpcReply(id: request.id, ok: true)));
  return engine;
}

/// What a test of the screen holds: the handoff client, the engine behind the controller, the store, and
/// what the screen's builders were given.
class _Fixture {
  _Fixture._(this.client, this.engine, this.store, this.controller);

  /// Starts a controller over an answering engine. Everything is disposed when the test ends.
  static Future<_Fixture> create() async {
    final engine = _answeringEngine();
    final store = HostStore(_MemoryBackend());
    final controller = AppController(engine, store);
    addTearDown(controller.dispose);
    addTearDown(engine.close);
    await controller.start();
    final client = FakeEngineClient();
    addTearDown(client.close);
    return _Fixture._(client, engine, store, controller);
  }

  final FakeEngineClient client;
  final FakeEngineHost engine;
  final HostStore store;
  final AppController controller;

  /// The host ids the host screen was built for, in order.
  final List<String> hostScreensOpened = [];

  /// The links the QR builder was given, in order. A rebuild gives the same link again.
  final List<String> shownLinks = [];

  /// The screen under test, wired to this fixture.
  HandoffTvScreen screen() => HandoffTvScreen(
    client: client,
    controller: controller,
    store: store,
    hostScreenBuilder: (context, hostId) {
      hostScreensOpened.add(hostId);
      return const Center(key: _hostScreenKey, child: Text('Host screen'));
    },
    qrBuilder: (context, link) {
      shownLinks.add(link);
      return const SizedBox(key: _qrKey, width: 200, height: 200);
    },
  );
}

/// The screen in a MaterialApp, so it has a Navigator.
Widget _app(Widget home) => MaterialApp(home: home);

/// Lets the replies and events run, and one second of timers.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// Passes [event] to the screen's client and pumps the frames it causes. The clock does not move, so a
/// countdown stays where it was.
Future<void> _deliver(WidgetTester tester, FakeEngineClient client, IpcEvent event) async {
  client.push(event);
  await tester.pump();
  await tester.pump();
}

/// Each text the page shows, as its own string, so a check can match one exactly. It reads Text, RichText,
/// EditableText (SelectableText) and Tooltip messages, so a link shown by any of them is found.
List<String> _shownTexts(WidgetTester tester) => [
  for (final widget in tester.widgetList<Text>(find.byType(Text, skipOffstage: false)))
    widget.data ?? widget.textSpan?.toPlainText() ?? '',
  for (final widget in tester.widgetList<RichText>(find.byType(RichText, skipOffstage: false)))
    widget.text.toPlainText(),
  for (final widget in tester.widgetList<EditableText>(
    find.byType(EditableText, skipOffstage: false),
  ))
    widget.controller.text,
  for (final widget in tester.widgetList<Tooltip>(find.byType(Tooltip, skipOffstage: false)))
    widget.message ?? '',
];

/// Whether the page shows the countdown [time], written as m:ss, with or without a leading zero.
bool _showsCountdown(WidgetTester tester, String time) =>
    _shownTexts(tester).any((text) => text == time || text == '0$time');

// The capture of every channel a line can take (debugPrint, print, FlutterError reports, and dart:io stdout
// and stderr), as log_secrets_test.dart does it.
final List<String> _lines = [];

/// The text of the FlutterError sentinel. The capture does not pass it on to the handler set before.
const _flutterErrorSentinel = 'sentinel: FlutterError';

/// A stdout or stderr that keeps each text written to it in [_sink]. The flow writes only these members.
class _CapturingStdout implements Stdout {
  _CapturingStdout(this._sink);

  final List<String> _sink;

  @override
  void write(Object? object) => _sink.add('$object');

  @override
  void writeln([Object? object = '']) => _sink.add('$object');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _sink.add(objects.join(separator));

  @override
  void writeCharCode(int charCode) => _sink.add(String.fromCharCode(charCode));

  @override
  void add(List<int> data) => _sink.add(utf8.decode(data, allowMalformed: true));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Runs [flow] with every channel a line can take routed into [_lines]. Each hook is restored before this
/// returns, because flutter_test fails a test that leaves one changed.
Future<void> _capturing(Future<void> Function() flow) async {
  _lines.clear();
  final debugPrintBefore = debugPrint;
  final onErrorBefore = FlutterError.onError;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) _lines.add(message);
  };
  FlutterError.onError = (details) {
    _lines.add(details.toString());
    _lines.add(details.exceptionAsString());
    // Any other report also goes to the handler set before, so a framework error still fails the test.
    if (details.exception != _flutterErrorSentinel) onErrorBefore?.call(details);
  };
  try {
    await IOOverrides.runZoned(
      () => runZoned(
        flow,
        zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => _lines.add(line)),
      ),
      stdout: () => _CapturingStdout(_lines),
      stderr: () => _CapturingStdout(_lines),
    );
  } finally {
    debugPrint = debugPrintBefore;
    FlutterError.onError = onErrorBefore;
  }
}

/// Proves the capture sees every channel, so that an empty capture means that nothing was printed.
void _expectCaptureWorks() {
  debugPrint('sentinel: debugPrint');
  // The app never calls print; the sentinel uses it only to prove the zone capture sees it.
  // ignore: avoid_print
  print('sentinel: print');
  FlutterError.reportError(FlutterErrorDetails(exception: _flutterErrorSentinel));
  stdout.writeln('sentinel: stdout');
  stderr.writeln('sentinel: stderr');
  for (final sentinel in [
    'sentinel: debugPrint',
    'sentinel: print',
    _flutterErrorSentinel,
    'sentinel: stdout',
    'sentinel: stderr',
  ]) {
    expect(
      _lines.any((line) => line.contains(sentinel)),
      isTrue,
      reason: 'the capture sees "$sentinel"',
    );
  }
  _lines.clear();
}

void main() {
  group('the TV handoff screen', () {
    testWidgets(
      'opening the screen sends handoff.listen once and draws no code before handoff.code',
      (tester) async {
        final f = await _Fixture.create();
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(1));
        expect(f.client.requestsOf<HandoffCancelRequest>(), isEmpty);
        expect(f.shownLinks, isEmpty, reason: 'no code is drawn before handoff.code arrives');
        expect(find.byKey(_qrKey), findsNothing);
      },
    );

    testWidgets(
      'handoff.code draws its link as a QR code, with the scan text and a countdown that runs down from 5:00',
      (tester) async {
        final f = await _Fixture.create();
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        await _deliver(tester, f.client, HandoffCodeEvent(link: _link));

        expect(f.shownLinks.toSet(), equals({_link}), reason: 'the QR code is the link');
        expect(find.byKey(_qrKey), findsOneWidget);
        expect(find.text('Scan with the HoleBridge app on your phone'), findsOneWidget);
        expect(_showsCountdown(tester, '5:00'), isTrue, reason: 'the countdown starts at 5:00');

        await tester.pump(const Duration(minutes: 1));
        expect(_showsCountdown(tester, '4:00'), isTrue, reason: 'one minute later it reads 4:00');
        expect(_showsCountdown(tester, '5:00'), isFalse);
      },
    );

    testWidgets(
      'handoff.received saves the host with its name, key and application key, connects it and opens its host screen',
      (tester) async {
        final f = await _Fixture.create();
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        await _deliver(
          tester,
          f.client,
          HandoffReceivedEvent(name: _hostName, key: _key, appKey: _appKey),
        );
        await _settle(tester);

        final hosts = await f.store.hosts();
        expect(hosts, hasLength(1), reason: 'the received host is saved once');
        expect(hosts.single.name, _hostName);
        expect(hosts.single.key, _key);
        expect(await f.store.appKeys(), [orderedEquals(_appKey)]);

        final connect = f.engine.requestsOf<ConnectRequest>().single;
        expect(connect.host, _hostName, reason: 'connected under the saved name');
        expect(connect.key, _key);
        expect(connect.appKey, orderedEquals(_appKey));

        expect(f.hostScreensOpened, [hosts.single.id]);
        expect(find.byKey(_hostScreenKey), findsOneWidget);
      },
    );

    testWidgets(
      'a received host whose key is already stored is not added again: it is connected and its screen opens',
      (tester) async {
        final f = await _Fixture.create();
        final stored = await f.store.addHost(name: _storedName, key: _key, appKey: _appKey);
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        await _deliver(
          tester,
          f.client,
          HandoffReceivedEvent(name: _hostName, key: _key, appKey: _appKey),
        );
        await _settle(tester);

        expect(await f.store.hosts(), hasLength(1), reason: 'no second host for the same key');
        final connect = f.engine.requestsOf<ConnectRequest>().single;
        expect(connect.host, _storedName, reason: 'connected under the stored name');
        expect(f.hostScreensOpened, [stored.id]);
        expect(find.byKey(_hostScreenKey), findsOneWidget);
      },
    );

    testWidgets(
      'leaving the screen sends handoff.cancel once, and nothing is cancelled while it is open',
      (tester) async {
        final f = await _Fixture.create();
        await tester.pumpWidget(
          _app(
            Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => f.screen())),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await _settle(tester);
        await _deliver(tester, f.client, HandoffCodeEvent(link: _link));
        expect(
          f.client.requestsOf<HandoffCancelRequest>(),
          isEmpty,
          reason: 'the screen is still open',
        );

        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));

        expect(f.client.requestsOf<HandoffCancelRequest>(), hasLength(1));
      },
    );

    testWidgets(
      'HB-HANDOFF-EXPIRED shows the error and no code; Try again clears it, listens again and shows the new code',
      (tester) async {
        final f = await _Fixture.create();
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);
        await _deliver(tester, f.client, HandoffCodeEvent(link: _link));
        await tester.pump(const Duration(minutes: 2));
        expect(_showsCountdown(tester, '3:00'), isTrue, reason: 'two minutes into the first code');

        await _deliver(
          tester,
          f.client,
          const ErrorEvent(code: 'HB-HANDOFF-EXPIRED', detail: 'the code timed out'),
        );

        expect(find.text('HB-HANDOFF-EXPIRED'), findsOneWidget);
        expect(find.text('Try again'), findsOneWidget);
        expect(find.byKey(_qrKey), findsNothing, reason: 'an expired code is not shown');
        expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(1));

        await tester.tap(find.text('Try again'));
        await _settle(tester);

        expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(2));
        expect(find.text('HB-HANDOFF-EXPIRED'), findsNothing);

        await _deliver(tester, f.client, HandoffCodeEvent(link: _link2));

        expect(f.shownLinks.last, _link2, reason: 'the new code is drawn, not the expired one');
        expect(find.byKey(_qrKey), findsOneWidget);
        expect(
          _showsCountdown(tester, '5:00'),
          isTrue,
          reason: 'the new code has its own 5 minutes',
        );

        await tester.pump(const Duration(minutes: 1));
        expect(_showsCountdown(tester, '4:00'), isTrue, reason: 'the new code counts down too');
      },
    );

    testWidgets('a handoff.listen reply with ok false shows its code and draws no code', (
      tester,
    ) async {
      final f = await _Fixture.create();
      f.client.onRequest = (request) => request is HandoffListenRequest
          ? IpcReply(
              id: request.id,
              ok: false,
              code: 'HB-HANDOFF-UNREACHABLE',
              detail: 'no LAN address to listen on',
            )
          : IpcReply(id: request.id, ok: true);

      await tester.pumpWidget(_app(f.screen()));
      await _settle(tester);

      expect(find.text('HB-HANDOFF-UNREACHABLE'), findsOneWidget);
      expect(find.byKey(_qrKey), findsNothing);
      expect(find.text('Scan with the HoleBridge app on your phone'), findsNothing);
    });

    testWidgets(
      'the handoff link, its secret and the host key are never printed, and never shown as text',
      (tester) async {
        final f = await _Fixture.create();
        // The texts the screen showed at each step, read while it was still on screen: a received host
        // may replace it with the host screen.
        final shownWhileOpen = <String>[];

        await _capturing(() async {
          _expectCaptureWorks();
          await tester.pumpWidget(_app(f.screen()));
          await _settle(tester);
          await _deliver(tester, f.client, HandoffCodeEvent(link: _link));
          shownWhileOpen.addAll(_shownTexts(tester));
          await _deliver(
            tester,
            f.client,
            const ErrorEvent(code: 'HB-HANDOFF-EXPIRED', detail: 'the code timed out'),
          );
          shownWhileOpen.addAll(_shownTexts(tester));
          await tester.tap(find.text('Try again'));
          await _settle(tester);
          await _deliver(tester, f.client, HandoffCodeEvent(link: _link2));
          shownWhileOpen.addAll(_shownTexts(tester));
          await _deliver(
            tester,
            f.client,
            HandoffReceivedEvent(name: _hostName, key: _key, appKey: _appKey),
          );
          await _settle(tester);
        });

        // The flow ran to the end, so the check covers the add as well as the code.
        expect(find.byKey(_hostScreenKey), findsOneWidget);
        expect(f.shownLinks, isNotEmpty, reason: 'the flow drew codes, so the check covers them');
        _expectNoSecretIn(_lines, where: 'the handoff flow, printed');
        expect(shownWhileOpen, contains('Scan with the HoleBridge app on your phone'));
        _expectNoSecretIn(
          shownWhileOpen,
          where: 'the handoff flow, shown text while the code was up',
        );
        _expectNoSecretIn(_shownTexts(tester), where: 'the handoff flow, shown text at the end');
        _lines.clear();
      },
    );

    testWidgets('a handoff.code that arrives before the handoff.listen reply is shown', (
      tester,
    ) async {
      final f = await _Fixture.create();
      // The engine emits handoff.code while it handles handoff.listen, so the event comes before the
      // reply (app/engine/lib/engine.js, handoffListen; app/engine/lib/ipc.js, createServer).
      f.client.onRequest = (request) {
        if (request is HandoffListenRequest) f.client.push(HandoffCodeEvent(link: _link));
        return IpcReply(id: request.id, ok: true);
      };

      await tester.pumpWidget(_app(f.screen()));
      await _settle(tester);

      expect(f.shownLinks.toSet(), equals({_link}), reason: 'the code that came first is drawn');
      expect(find.byKey(_qrKey), findsOneWidget);
    });

    testWidgets('an error event with another code leaves the code on screen', (tester) async {
      final f = await _Fixture.create();
      await tester.pumpWidget(_app(f.screen()));
      await _settle(tester);
      await _deliver(tester, f.client, HandoffCodeEvent(link: _link));

      await _deliver(
        tester,
        f.client,
        const ErrorEvent(code: 'HB-LIMIT-REACHED', detail: 'a stream of another host'),
      );

      expect(find.byKey(_qrKey), findsOneWidget, reason: 'only HB-HANDOFF-EXPIRED ends the code');
      expect(find.text('Try again'), findsNothing);
      expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(1));
    });

    testWidgets('leaving before handoff.code arrives still sends handoff.cancel once', (
      tester,
    ) async {
      final f = await _Fixture.create();
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => f.screen())),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await _settle(tester);
      expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(1));
      expect(f.shownLinks, isEmpty, reason: 'no code has arrived yet');

      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(f.client.requestsOf<HandoffCancelRequest>(), hasLength(1));
    });

    testWidgets(
      'a received host whose name another stored host has is saved under the first free "name 2" or later',
      (tester) async {
        // Two other hosts with other keys, under the name the box carries and under "name 2".
        const otherKey = 'HJKMNPQRS';
        const thirdKey = 'ZXVTSRQPN';
        final f = await _Fixture.create();
        await f.store.addHost(name: _hostName, key: otherKey, appKey: _appKey);
        await f.store.addHost(name: '$_hostName 2', key: thirdKey, appKey: _appKey);
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        await _deliver(
          tester,
          f.client,
          HandoffReceivedEvent(name: _hostName, key: _key, appKey: _appKey),
        );
        await _settle(tester);

        final hosts = await f.store.hosts();
        expect(hosts, hasLength(3), reason: 'the received host is saved once, as a third host');
        final added = hosts.last;
        expect(added.key, _key);
        expect(added.name, '$_hostName 3', reason: 'the first two names are taken');
        expect(f.engine.requestsOf<ConnectRequest>().single.host, '$_hostName 3');
        expect(f.hostScreensOpened, [added.id]);
      },
    );

    testWidgets(
      'an engine failure of handoff.listen shows a notice with Try again, and Try again listens again',
      (tester) async {
        final f = await _Fixture.create();
        f.client.onRequest = (request) => throw StateError('the engine is not running');
        await tester.pumpWidget(_app(f.screen()));
        await _settle(tester);

        expect(find.text('The app engine did not answer. Try again.'), findsOneWidget);
        expect(find.text('Try again'), findsOneWidget);
        expect(find.byKey(_qrKey), findsNothing);

        f.client.onRequest = null;
        await tester.tap(find.text('Try again'));
        await _settle(tester);
        await _deliver(tester, f.client, HandoffCodeEvent(link: _link));

        expect(f.client.requestsOf<HandoffListenRequest>(), hasLength(2));
        expect(f.shownLinks.last, _link, reason: 'the code after Try again is drawn');
        expect(find.byKey(_qrKey), findsOneWidget);
      },
    );

    testWidgets(
      'a received host the controller cannot connect is still saved, and its host screen opens',
      (tester) async {
        final f = await _Fixture.create();
        // A controller that was never started has no engine client, so its connect fails with StateError.
        final unstarted = AppController(f.engine, f.store);
        addTearDown(unstarted.dispose);
        await tester.pumpWidget(
          _app(
            HandoffTvScreen(
              client: f.client,
              controller: unstarted,
              store: f.store,
              hostScreenBuilder: (context, hostId) {
                f.hostScreensOpened.add(hostId);
                return const Center(key: _hostScreenKey, child: Text('Host screen'));
              },
              qrBuilder: (context, link) => const SizedBox(width: 200, height: 200),
            ),
          ),
        );
        await _settle(tester);

        await _deliver(
          tester,
          f.client,
          HandoffReceivedEvent(name: _hostName, key: _key, appKey: _appKey),
        );
        await _settle(tester);

        final hosts = await f.store.hosts();
        expect(hosts, hasLength(1), reason: 'the host the TV accepted is saved');
        expect(f.hostScreensOpened, [hosts.single.id]);
        expect(find.byKey(_hostScreenKey), findsOneWidget);
      },
    );

    testWidgets('a handoff.cancel the engine fails raises no error when the screen is left', (
      tester,
    ) async {
      final f = await _Fixture.create();
      f.client.onRequest = (request) => request is HandoffCancelRequest
          ? throw StateError('the engine is not running')
          : IpcReply(id: request.id, ok: true);
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => f.screen())),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await _settle(tester);

      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      expect(f.client.requestsOf<HandoffCancelRequest>(), hasLength(1));
      expect(tester.takeException(), isNull);
    });
  });
}
