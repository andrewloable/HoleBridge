// Tests of opening /k and /h links in the installed app (HoleBridge-hb5.10.8): what each link asks for
// (actionFor), what the app shows for it, and the platform declarations that make the OS hand the app its
// links (the Android intent filter, the iOS associated domain). A key link only fills in Add host: the
// host is added when the user taps Add host (owner decision 2026-12-19).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/engine/lifecycle.dart';
import 'package:holebridge/src/links/incoming_links.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/add_host_screen.dart';
import 'package:holebridge/src/ui/handoff_send_screen.dart';
import 'package:material_ui/material_ui.dart';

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

// Test values only (docs/security.md), as in test/links/links_test.dart.
const _key = '7KQM4X9TR';
final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => i));
const _keyLink = 'https://holebridge.loable.tech/k#7KQM4X9TR.000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';
final _handoffLink = 'https://holebridge.loable.tech/h#1.${'1' * 64}.${'2' * 32}.40123.192.0.2.10';

/// The text Add host shows for a link the app was opened with, and its button.
const _confirmText = 'Add the host from this link?';
const _addFromLinkKey = Key('add-from-link');

/// Lets the start, the store reads and a pushed route finish, without pumpAndSettle: a progress indicator
/// on screen never settles.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// The app over a fake engine that answers every request ok, with [links] as the links it is opened with.
Future<({HostStore store, StreamController<String> links})> _pumpApp(WidgetTester tester) async {
  final store = HostStore(_MemoryBackend());
  final host = FakeEngineHost();
  host.onRequest = (request) => host.deliver(encode(IpcReply(id: request.id, ok: true)));
  addTearDown(host.close);
  final links = StreamController<String>.broadcast();
  addTearDown(links.close);
  await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.android, links: links.stream));
  await _settle(tester);
  return (store: store, links: links);
}

Finder _addHostWith(String link) =>
    find.byWidgetPredicate((widget) => widget is AddHostScreen && widget.initialLink == link);

void main() {
  group('actionFor', () {
    test('a key link asks for Add host with the link as opened', () {
      final action = actionFor(_keyLink);

      expect(action, isA<AddHostFromLink>());
      expect((action as AddHostFromLink).link, _keyLink);
    });

    test('a handoff link asks for the handoff send screen with the link text as opened, not rebuilt', () {
      final action = actionFor(_handoffLink);

      expect(action, isA<SendHandoff>());
      expect((action as SendHandoff).link, _handoffLink);
    });

    test('anything else is invalid with its catalog code', () {
      expect((actionFor('not a link') as InvalidLink).code, 'HB-KEY-INVALID');
      expect(
        (actionFor('https://holebridge.loable.tech/k#7KQM4X9TR.${'F' * 64}') as InvalidLink).code,
        'HB-APPKEY-INVALID',
        reason: 'the parse error names the code',
      );
      expect(
        (actionFor('https://holebridge.loable.tech/h#1.${'1' * 64}.${'2' * 32}.65536.192.0.2.10') as InvalidLink).code,
        'HB-KEY-INVALID',
        reason: 'a handoff fault has no code of its own',
      );
    });
  });

  group('the app', () {
    testWidgets('a /k link opens Add host with the link filled in; the host is added only on Add host', (
      tester,
    ) async {
      final app = await _pumpApp(tester);

      app.links.add(_keyLink);
      await _settle(tester);

      expect(_addHostWith(_keyLink), findsOneWidget, reason: 'Add host opens with the link');
      expect(find.text(_confirmText), findsOneWidget);
      expect(find.textContaining(_key), findsNothing, reason: 'the key is not shown');
      expect(await app.store.hosts(), isEmpty, reason: 'nothing is saved before the tap');

      await tester.tap(find.byKey(_addFromLinkKey));
      await _settle(tester);

      final hosts = await app.store.hosts();
      expect(hosts, hasLength(1), reason: 'the tap adds the host');
      expect(hosts.single.key, _key, reason: 'with the key from the link');
      expect(await app.store.appKeys(), [_appKey], reason: 'and its application key');
    });

    testWidgets('a /h link opens the handoff send screen with the link text as opened', (tester) async {
      final app = await _pumpApp(tester);

      app.links.add(_handoffLink);
      await _settle(tester);

      final screen = tester.widget<HandoffSendScreen>(find.byType(HandoffSendScreen));
      expect(screen.link, _handoffLink);
    });

    testWidgets('an invalid link shows its error and opens nothing', (tester) async {
      final app = await _pumpApp(tester);
      final addHostScreens = find.byType(AddHostScreen).evaluate().length;

      app.links.add('https://holebridge.loable.tech/x#nothing');
      await _settle(tester);

      expect(find.text('HB-KEY-INVALID: Key is not valid'), findsOneWidget, reason: 'the error shows');
      expect(find.byType(AddHostScreen).evaluate().length, addHostScreens, reason: 'no Add host is pushed');
      expect(find.byType(HandoffSendScreen), findsNothing);
      expect(await app.store.hosts(), isEmpty);
    });
  });

  group('platform declarations', () {
    test('the Android manifest verifies https://holebridge.loable.tech/k and /h links (autoVerify)', () {
      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      final filters = RegExp(r'<intent-filter\b[^>]*>.*?</intent-filter>', dotAll: true).allMatches(manifest);
      final links = [
        for (final f in filters)
          if (f[0]!.contains('android:autoVerify="true"')) f[0]!,
      ];

      expect(links, isNotEmpty, reason: 'an intent filter with android:autoVerify="true"');
      final filter = links.join('\n');
      expect(filter, contains('android.intent.action.VIEW'));
      expect(filter, contains('android.intent.category.DEFAULT'));
      expect(filter, contains('android.intent.category.BROWSABLE'));
      expect(filter, contains('android:scheme="https"'));
      expect(filter, contains('android:host="holebridge.loable.tech"'));
      expect(filter, contains('android:pathPrefix="/k"'));
      expect(filter, contains('android:pathPrefix="/h"'));
    });

    test('the iOS app declares the associated domain applinks:holebridge.loable.tech', () {
      final entitlements = File('ios/Runner/Runner.entitlements');
      expect(entitlements.existsSync(), isTrue, reason: 'ios/Runner/Runner.entitlements exists');
      final text = entitlements.readAsStringSync();
      expect(text, contains('<key>com.apple.developer.associated-domains</key>'));
      expect(text, contains('<string>applinks:holebridge.loable.tech</string>'));
      expect(
        File('ios/Runner.xcodeproj/project.pbxproj').readAsStringSync(),
        contains('CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;'),
        reason: 'the Runner target uses the entitlements',
      );
    });
  });
}
