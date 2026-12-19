// Tests for the phone side of the handoff (docs/architecture.md#adding-a-host-to-a-tv-handoff, docs/decisions.md
// D36). The phone opens the TV's /h link, the user picks one of the hosts the phone holds and confirms, and the
// phone sends that host with handoff.send. FakeEngineClient records each request and answers it.
//
// The log check follows test/log_secrets_test.dart: the flows run with debugPrint, print, FlutterError reports
// and dart:io stdout and stderr routed into a capture, and no line of it may hold a key, an application key or
// the handoff secret.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/errors.g.dart';
import 'package:holebridge/src/keys/normalize.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/handoff_send_screen.dart';

import '../helpers/fake_engine_client.dart';

/// An in-memory SecureBackend, as the one in test/ui/add_host_screen_test.dart is.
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

// Test values only (docs/security.md). Two hosts with different keys and different application keys, so a
// send that carries the other host's key or application key shows. The keys use the Crockford alphabet.
final _appKeyHome = Uint8List.fromList(List<int>.generate(32, (i) => (i * 37 + 11) & 0xff));
final _appKeyGarage = Uint8List.fromList(List<int>.generate(32, (i) => (i * 53 + 7) & 0xff));
const _nameHome = 'Home';
const _keyHome = '7KQM4X9TR';
const _nameGarage = 'Garage';
const _keyGarage = 'HJKMNPQRS';

// The TV's handoff link, in the shape of handoff.code: a public key of 64 hex digits, a secret of 32, the port
// and one LAN address. A test value only.
final _tvPublicKeyHex = List.filled(32, '3c').join();
final _secretHex = List.filled(16, 'a5').join();
final _link = 'https://holebridge.app/h#1.$_tvPublicKeyHex.$_secretHex.49152.192.168.1.20';

// The texts the screen shows. The success and refusal texts come from the task's design; the no-host text is
// the wording chosen for this screen.
const _successText = 'The TV added the host.';
const _refusedText = 'The TV refused it';
const _noHostText = 'This phone needs a host first. Add one, then send it to the TV.';
const _engineNoticeText = 'The app engine did not answer. Try again.';
const _notSentText = 'The host was not sent. Try again.';

String _confirmText(String name) => 'Send $name to this TV?';

/// The screen under test in a MaterialApp, so it has a Navigator and a theme.
Widget _app(Widget home) => MaterialApp(home: home);

HandoffSendScreen _screen(FakeEngineClient client, HostStore store) =>
    HandoffSendScreen(link: _link, client: client, store: store);

/// Lets the store reads and the engine's replies run, as the add-host tests do.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

/// A store holding Home and Garage, each with its own application key.
Future<HostStore> _storeWithTwoHosts() async {
  final store = HostStore(_MemoryBackend());
  await store.addHost(name: _nameHome, key: _keyHome, appKey: _appKeyHome);
  await store.addHost(name: _nameGarage, key: _keyGarage, appKey: _appKeyGarage);
  return store;
}

/// Taps the host called [name], then Send in its confirmation.
Future<void> _pickAndConfirm(WidgetTester tester, String name) async {
  await tester.tap(find.text(name));
  await _settle(tester);
  await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Send')));
  await _settle(tester);
}

/// The handoff.send requests the client has, in the order they were sent.
List<HandoffSendRequest> _sends(FakeEngineClient client) =>
    client.requestsOf<HandoffSendRequest>().toList();

/// The text each Text widget shows, offstage ones included, so a check sees every text on the screen.
List<String> _shownTexts(WidgetTester tester) => [
  for (final widget in tester.widgetList<Text>(find.byType(Text, skipOffstage: false)))
    widget.data ?? widget.textSpan?.toPlainText() ?? '',
];

/// The forms a 9-symbol key takes in text: normalized and dashed.
Map<String, String> _keyForms(String what, String normalized) => {
  '$what, normalized': normalized,
  '$what, dashed': formatKey(normalized),
};

/// The forms an application key takes in text: hex, base64 and base64url, padded and unpadded, and the bytes as
/// a Dart list (Uint8List.toString() prints the same list in brackets).
Map<String, String> _appKeyForms(String what, Uint8List bytes) => {
  '$what, hex': [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join(),
  '$what, base64': base64Encode(bytes),
  '$what, base64 without padding': base64Encode(bytes).replaceAll('=', ''),
  '$what, base64url': base64Url.encode(bytes),
  '$what, as a Dart list': bytes.join(', '),
};

/// Every secret the flows use, in each form, by name. The checks ignore case, as the redaction does. Both hosts
/// are listed: the screen must send only the host picked, and print or show neither host's secrets.
final Map<String, String> _secrets = {
  ..._keyForms('the Home key', _keyHome),
  ..._keyForms('the Garage key', _keyGarage),
  ..._appKeyForms('the Home application key', _appKeyHome),
  ..._appKeyForms('the Garage application key', _appKeyGarage),
  'the handoff secret, hex': _secretHex,
  'the handoff link, as text': _link,
  'the handoff link, fragment': _link.substring(_link.indexOf('#') + 1),
};

/// Fails for each secret that the screen shows as text. The reason names the secret and never the text, so a
/// failure does not print it.
void _expectNoSecretShown(WidgetTester tester) {
  final shown = [for (final text in _shownTexts(tester)) text.toLowerCase()];
  for (final entry in _secrets.entries) {
    final leaked = shown.any((text) => text.contains(entry.value.toLowerCase()));
    expect(leaked, isFalse, reason: 'the screen shows ${entry.key}');
  }
}

/// What the capture wrote while a flow ran: debugPrint, print, FlutterError reports, stdout and stderr.
final List<String> _lines = [];

/// The text of the FlutterError sentinel. The capture does not pass it on to the handler that was set before.
const _flutterErrorSentinel = 'sentinel: FlutterError';

/// A stdout or stderr that keeps each text written to it in [_sink] instead of the console. The flows write
/// only these members. Every other member goes to noSuchMethod, which returns null.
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

/// Runs [flow] with every channel a line can take routed into [_lines]: debugPrint, print (a zone spec),
/// FlutterError reports (FlutterError.onError), and dart:io stdout and stderr (IOOverrides). Each hook is
/// restored before this returns, because flutter_test fails a test that leaves one changed.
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
    // Any other report also goes to the handler that was set before, so the test still fails on a framework
    // error. The sentinel goes to the capture only.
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

/// Proves the capture sees every channel, so that an empty capture means that no line was printed.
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

/// Fails for each captured line that holds a secret. The reason names what the line holds, never the line.
void _expectNoSecretPrinted(String where) {
  for (var i = 0; i < _lines.length; i++) {
    final lower = _lines[i].toLowerCase();
    final found = [
      for (final entry in _secrets.entries)
        if (lower.contains(entry.value.toLowerCase())) entry.key,
    ];
    expect(
      found,
      isEmpty,
      reason: '$where: printed line ${i + 1} of ${_lines.length} holds ${found.join(', ')}',
    );
  }
}

void main() {
  testWidgets('a /h link opens the screen listing the stored hosts, and sends nothing', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();

    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    expect(find.text(_nameHome), findsOneWidget);
    expect(find.text(_nameGarage), findsOneWidget);
    expect(client.requests, isEmpty, reason: 'opening the link sends no request');
  });

  testWidgets('confirming sends handoff.send with that host\'s key and application key', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameGarage);

    expect(client.requests, hasLength(1), reason: 'one request, the send');
    final sent = _sends(client);
    expect(sent, hasLength(1));
    expect(sent.single.link, _link, reason: 'the TV link goes as it was given');
    expect(sent.single.name, _nameGarage);
    expect(sent.single.key, _keyGarage, reason: 'the 9 symbols, normalized, without dashes');
    expect(sent.single.appKey, _appKeyGarage, reason: 'the application key of the host picked');
  });

  testWidgets('only the host picked is sent: the other host\'s key and application key are not', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    expect(client.requests, hasLength(1), reason: 'one request, the send');
    final sent = _sends(client).single;
    expect(sent.name, _nameHome);
    expect(sent.key, _keyHome);
    expect(sent.appKey, _appKeyHome);
    expect(sent.key, isNot(_keyGarage), reason: 'the other host\'s key is not sent');
    expect(
      sent.appKey,
      isNot(_appKeyGarage),
      reason: 'the other host\'s application key is not sent',
    );
  });

  testWidgets('a tap on a host asks first: Cancel sends nothing, and nothing is sent by the tap', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await tester.tap(find.text(_nameHome));
    await _settle(tester);
    expect(
      find.text(_confirmText(_nameHome)),
      findsOneWidget,
      reason: 'the confirmation names the host',
    );
    expect(client.requests, isEmpty, reason: 'a tap on a host sends nothing');

    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Cancel')));
    await _settle(tester);
    expect(
      find.text(_confirmText(_nameHome)),
      findsNothing,
      reason: 'Cancel closes the confirmation',
    );
    expect(client.requests, isEmpty, reason: 'Cancel sends nothing');
  });

  testWidgets('a success reply shows the success message and no error code', (tester) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    expect(find.text(_successText), findsOneWidget);
    expect(find.textContaining('HB-'), findsNothing, reason: 'no error code is shown');
  });

  testWidgets('HB-HANDOFF-UNREACHABLE shows its code and its catalog fix text', (tester) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    client.onRequest = (request) =>
        IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-UNREACHABLE');
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    final entry = errorCatalog['HB-HANDOFF-UNREACHABLE']!;
    expect(find.text('HB-HANDOFF-UNREACHABLE'), findsOneWidget);
    expect(
      find.text(entry.fix),
      findsOneWidget,
      reason: 'the fix: the same network, not a guest network',
    );
    expect(find.text(_successText), findsNothing);
    expect(find.text(_refusedText), findsNothing, reason: 'an unreachable TV is not a refusal');
  });

  testWidgets('a refused reply shows "The TV refused it" and not the success message', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    client.onRequest = (request) => IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-REFUSED');
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    expect(find.text(_refusedText), findsOneWidget);
    expect(find.text(_successText), findsNothing);
    expect(
      find.text(errorCatalog['HB-HANDOFF-UNREACHABLE']!.fix),
      findsNothing,
      reason: 'a refusal is not shown with the unreachable fix',
    );
  });

  testWidgets(
    'with no stored hosts the screen says this phone needs a host first, and sends nothing',
    (tester) async {
      final client = FakeEngineClient();
      addTearDown(client.close);
      final store = HostStore(_MemoryBackend());
      await tester.pumpWidget(_app(_screen(client, store)));
      await _settle(tester);

      expect(find.text(_noHostText), findsOneWidget);
      expect(find.text('Send'), findsNothing, reason: 'there is no host to send');
      expect(client.requests, isEmpty);
    },
  );

  testWidgets('the screen shows no key, application key, handoff secret or link as text', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);
    _expectNoSecretShown(tester);

    await tester.tap(find.text(_nameGarage));
    await _settle(tester);
    _expectNoSecretShown(tester);

    await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Send')));
    await _settle(tester);
    expect(find.text(_successText), findsOneWidget, reason: 'the send went through');
    _expectNoSecretShown(tester);
  });

  testWidgets('an engine that fails the request leaves the screen usable, with no success shown', (
    tester,
  ) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    client.onRequest = (_) => throw StateError('the engine is not running');
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    expect(_sends(client), hasLength(1), reason: 'the send was attempted once');
    expect(find.text(_successText), findsNothing);
    expect(find.text(_nameHome), findsOneWidget, reason: 'the hosts are still listed');
  });

  testWidgets('opening, picking, sending and each kind of reply print no secret', (tester) async {
    final replies = <String, IpcReply Function(IpcRequest request)>{
      'an ok reply': (request) => IpcReply(id: request.id, ok: true),
      'a refused reply': (request) =>
          IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-REFUSED'),
      'an unreachable reply': (request) =>
          IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-UNREACHABLE'),
      'an engine failure': (_) => throw StateError('the engine is not running'),
    };
    final store = await _storeWithTwoHosts();

    await _capturing(() async {
      _expectCaptureWorks();
      for (final reply in replies.entries) {
        final client = FakeEngineClient();
        client.onRequest = reply.value;
        await tester.pumpWidget(_app(_screen(client, store)));
        await _settle(tester);
        await _pickAndConfirm(tester, _nameGarage);
        expect(_sends(client), hasLength(1), reason: '${reply.key}: the send was made');
        await client.close();
      }
    });

    _expectNoSecretPrinted('the handoff screen');
  });

  // Edge cases added to the eleven above (hb5.22.7): the engine's failure shows a notice, Send closes the
  // confirmation whatever the reply, and a failed reply with no code says the host was not sent.

  testWidgets(
    'an engine that does not answer shows the engine notice, and the confirmation closes',
    (tester) async {
      final client = FakeEngineClient();
      addTearDown(client.close);
      client.onRequest = (_) => throw StateError('the engine is not running');
      final store = await _storeWithTwoHosts();
      await tester.pumpWidget(_app(_screen(client, store)));
      await _settle(tester);

      await _pickAndConfirm(tester, _nameHome);

      expect(find.text(_engineNoticeText), findsOneWidget, reason: 'the engine notice is shown');
      expect(find.byType(AlertDialog), findsNothing, reason: 'Send closes the confirmation');
      expect(find.text(_successText), findsNothing);
    },
  );

  testWidgets(
    'Send closes the confirmation whatever the reply, and a timeout is an engine failure',
    (tester) async {
      final replies = <String, IpcReply Function(IpcRequest request)>{
        'an ok reply': (request) => IpcReply(id: request.id, ok: true),
        'a refused reply': (request) =>
            IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-REFUSED'),
        'an unreachable reply': (request) =>
            IpcReply(id: request.id, ok: false, code: 'HB-HANDOFF-UNREACHABLE'),
        'a reply with no code': (request) => IpcReply(id: request.id, ok: false),
        'a timeout': (_) => throw TimeoutException('no reply'),
      };
      final store = await _storeWithTwoHosts();

      for (final reply in replies.entries) {
        final client = FakeEngineClient();
        client.onRequest = reply.value;
        await tester.pumpWidget(_app(_screen(client, store)));
        await _settle(tester);

        await _pickAndConfirm(tester, _nameGarage);

        expect(_sends(client), hasLength(1), reason: '${reply.key}: the send was made');
        expect(
          find.byType(AlertDialog),
          findsNothing,
          reason: '${reply.key}: the confirmation closes',
        );
        await client.close();
      }
    },
  );

  testWidgets('a failed reply with no error code says the host was not sent', (tester) async {
    final client = FakeEngineClient();
    addTearDown(client.close);
    client.onRequest = (request) => IpcReply(id: request.id, ok: false);
    final store = await _storeWithTwoHosts();
    await tester.pumpWidget(_app(_screen(client, store)));
    await _settle(tester);

    await _pickAndConfirm(tester, _nameHome);

    expect(find.text(_notSentText), findsOneWidget);
    expect(find.text(_successText), findsNothing);
  });
}
