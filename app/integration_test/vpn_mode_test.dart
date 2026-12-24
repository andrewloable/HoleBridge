// VPN mode end to end on an Android emulator (HoleBridge-hb5.5.10). Run by tool/run_vpn_e2e.sh, which starts the
// testnet and the host and builds this test with:
//   --dart-define=HOLEBRIDGE_TEST_BOOTSTRAP=<host:port>   the testnet, sent to the engine (spec/ipc.md, testnet)
//   --dart-define=HOLEBRIDGE_E2E_LINK=<key link>          the test host's link, with the spec's test application key
//
// The script builds this file as the app's entry point (flutter build apk -t), installs it, allows the VPN consent
// and the notification permission ahead (so no system dialog appears), and starts it; it reads this test's lines
// and result from logcat. The test drives the real app: it adds the host with Paste link, waits for its web tile,
// and turns VPN mode on in Settings. Then it prints "HB_VPN_E2E READY <dir>" and waits for <dir>/done (in this app's
// temp directory, which the script writes with adb shell run-as) while the script sends the app to the background
// and fetches http://web.host.internal/ and looks up example.com from the emulator's shell, which is the check.
// The test itself checks the app side: the host is added, its web tile shows, and VPN mode turns on. The script then
// swipes the app away, writes <dir>/reopened and starts it again: this second start checks that Settings shows VPN mode
// on, prints "HB_VPN_E2E REOPENED" and waits for <dir>/done.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/main.dart' as app;
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

const _link = String.fromEnvironment('HOLEBRIDGE_E2E_LINK');
const _bootstrap = String.fromEnvironment('HOLEBRIDGE_TEST_BOOTSTRAP');

final _vpnModeOn = find.byWidgetPredicate(
  (w) => w is SwitchListTile && w.key == const Key('vpn-mode-switch') && w.value,
  description: 'VPN mode switched on',
);

/// Pumps until [finder] finds a widget, or fails after [timeout].
Future<void> _waitFor(WidgetTester tester, Finder finder, {Duration timeout = const Duration(seconds: 90)}) async {
  final end = DateTime.now().add(timeout);
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(end)) {
      final shown = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().toList();
      fail('timed out waiting for $finder; the screen shows: $shown');
    }
    await tester.pump(const Duration(milliseconds: 250));
  }
}

/// Waits for [file] to exist, pumping frames meanwhile, or fails after [timeout].
Future<void> _waitForFile(WidgetTester tester, File file, Duration timeout) async {
  final end = DateTime.now().add(timeout);
  while (!file.existsSync()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for the script (${file.path})');
    await tester.pump(const Duration(milliseconds: 500));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('VPN mode: a host added by link is reached by name with the app in the background', (tester) async {
    expect(_link, isNotEmpty, reason: 'run this test with tool/run_vpn_e2e.sh');
    expect(_bootstrap, isNotEmpty, reason: 'run this test with tool/run_vpn_e2e.sh');
    final dir = Directory('${Directory.systemTemp.path}/vpn_e2e')..createSync(recursive: true);
    final done = File('${dir.path}/done');
    if (done.existsSync()) done.deleteSync();

    app.main();
    if (File('${dir.path}/reopened').existsSync()) {
      // The second start: the script swiped the app away with VPN mode on, and opened it again.
      await _waitFor(tester, find.byTooltip('Settings'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byTooltip('Settings').last);
      await _waitFor(tester, _vpnModeOn, timeout: const Duration(seconds: 30));
      // ignore: avoid_print
      print('HB_VPN_E2E REOPENED');
      await _waitForFile(tester, done, const Duration(minutes: 3));
      return;
    }
    await _waitFor(tester, find.text('Paste link'));
    await Clipboard.setData(const ClipboardData(text: _link));
    await tester.tap(find.text('Paste link'));
    // The host screen shows the web tile once the engine has connected over the testnet.
    await _waitFor(tester, find.text('web'));

    // The add-host screen under it has a Settings button too, on stage until the page transition ends.
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byTooltip('Settings').last);
    await _waitFor(tester, find.byKey(const Key('vpn-mode-switch')));
    await tester.tap(find.byKey(const Key('vpn-mode-switch')));
    await _waitFor(tester, _vpnModeOn);

    // ignore: avoid_print
    print('HB_VPN_E2E READY ${dir.path}');
    await _waitForFile(tester, done, const Duration(minutes: 3));
  });
}
