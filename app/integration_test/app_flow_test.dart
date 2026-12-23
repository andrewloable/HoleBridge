// The desktop app against a real Go host (HoleBridge-9be.2). Run by tool/run_app_e2e.sh, which starts the testnet, the
// host and its two services, and runs this test with:
//   --dart-define=HOLEBRIDGE_TEST_BOOTSTRAP=<host:port>   the testnet, sent to the engine (spec/ipc.md, testnet)
//   --dart-define=HOLEBRIDGE_E2E_LINK=<key link>          the test host's link, with the spec's test application key
//   --dart-define=HOLEBRIDGE_E2E_SEEN=<file>              where the web service writes the title of each page shown
//
// It drives the real app and the real engine: Paste link, the tiles, Open on the web service, Copy address on the ssh
// service. Two things are not the real ones, so that a run leaves nothing on the computer: the hosts are kept in memory
// and not in the keychain, and the clipboard is the test's own.
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app.dart';
import 'package:holebridge/src/engine/engine_host.dart';
import 'package:holebridge/src/engine/lifecycle.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/service_tile.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

const _link = String.fromEnvironment('HOLEBRIDGE_E2E_LINK');
const _bootstrap = String.fromEnvironment('HOLEBRIDGE_TEST_BOOTSTRAP');
const _seen = String.fromEnvironment('HOLEBRIDGE_E2E_SEEN');

class _MemoryBackend implements SecureBackend {
  final Map<String, String> _entries = {};

  @override
  Future<String?> read(String k) async => _entries[k];

  @override
  Future<void> write(String k, String v) async => _entries[k] = v;

  @override
  Future<void> delete(String k) async => _entries.remove(k);
}

/// Pumps until [done] is true, or fails with [what] and the texts on the screen.
Future<void> _until(WidgetTester tester, String what, bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 60));
  while (!done()) {
    if (DateTime.now().isAfter(end)) {
      final shown = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().toList();
      fail('timed out waiting for $what; the screen shows: $shown');
    }
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _button(String service, String label) => find.descendant(
  of: find.ancestor(of: find.text(service), matching: find.byType(ServiceTile)),
  matching: find.widgetWithText(TextButton, label),
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a host added by link shows its services; web opens in the app and ssh is reached at its address', (
    tester,
  ) async {
    for (final value in [_link, _bootstrap, _seen]) {
      expect(value, isNotEmpty, reason: 'run this test with tool/run_app_e2e.sh');
    }
    // macOS may turn accessibility on while the app runs, which flutter_test takes for a leak of the test's own.
    tester.platformDispatcher.semanticsEnabledTestValue = false;
    addTearDown(tester.platformDispatcher.clearSemanticsEnabledTestValue);
    String? clipboard = _link;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
      return call.method == 'Clipboard.getData' ? {'text': clipboard} : null;
    });

    final engine = EngineHost();
    addTearDown(engine.stop);
    await tester.pumpWidget(
      HoleBridgeApp(
        host: engine,
        store: HostStore(_MemoryBackend()),
        platform: io.Platform.isIOS ? Platform.ios : Platform.desktop,
        detectTv: () async => false,
      ),
    );
    await _until(tester, 'the first screen', () => find.text('Paste link').evaluate().isNotEmpty);
    await tester.tap(find.text('Paste link'));
    if (io.Platform.isIOS) {
      // The reason for the local network question, before the first host (lib/src/ui/local_network_screen.dart).
      await _until(tester, 'the local network screen', () => find.text('Continue').evaluate().isNotEmpty);
      await tester.pump(const Duration(seconds: 1)); // the page transition ends
      await tester.tap(find.text('Continue'));
    }
    bool enabled(Finder f) => f.evaluate().isNotEmpty && tester.widget<TextButton>(f).enabled;
    await _until(tester, 'both services', () => enabled(_button('web', 'Open')) && enabled(_button('ssh', 'Copy address')));
    expect(find.text('Direct'), findsOneWidget, reason: 'the route badge');
    await tester.pump(const Duration(seconds: 1)); // the page transition ends

    await tester.tap(_button('ssh', 'Copy address'));
    await _until(tester, 'the copied address', () => clipboard != _link);
    final [host, port] = clipboard!.split(':');
    expect(host, '127.0.0.1');
    await tester.runAsync(() async {
      final socket = await io.Socket.connect(host, int.parse(port), timeout: const Duration(seconds: 10));
      socket.write('through the tunnel\n');
      final line = utf8.decoder.bind(socket).transform(const LineSplitter()).first;
      expect(await line.timeout(const Duration(seconds: 10)), 'through the tunnel');
      socket.destroy();
    });

    await tester.tap(_button('web', 'Open'));
    final seen = io.File(_seen);
    await _until(tester, 'the page', () => seen.existsSync() && seen.readAsStringSync().trim().isNotEmpty);
    expect(seen.readAsStringSync().trim(), 'HoleBridge test page');
  });
}
