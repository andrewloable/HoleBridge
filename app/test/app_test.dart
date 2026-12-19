// The app root (lib/src/app.dart, run by lib/main.dart). It starts the engine once, registers the engine
// lifecycle after the start, shows the first screen, and on teardown removes the lifecycle and disposes
// the controller. The engine is a FakeEngineHost, so every host call is recorded in order.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app.dart';
import 'package:holebridge/src/browser/browser_screen.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:holebridge/src/engine/lifecycle.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/ui/add_host_screen.dart';
import 'package:holebridge/src/ui/diagnostics_screen.dart';
import 'package:holebridge/src/ui/host_screen.dart';
import 'package:holebridge/src/ui/service_tile.dart';
import 'package:holebridge/src/ui/settings_screen.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'helpers/fake_engine_host.dart';

// Test values only (docs/security.md): a 9-symbol key and a 32-byte application key.
const _keyA = '7KQM4X9TR';
final _appKey = Uint8List.fromList(List<int>.generate(32, (i) => i));

/// An in-memory SecureBackend, as the one in test/app_controller_test.dart is.
class _MemoryBackend implements SecureBackend {
  final Map<String, String> entries = {};

  @override
  Future<String?> read(String k) async {
    return entries[k];
  }

  @override
  Future<void> write(String k, String v) async {
    entries[k] = v;
  }

  @override
  Future<void> delete(String k) async {
    entries.remove(k);
  }
}

/// Lets the start, the store read and the lifecycle calls finish. It pumps a fixed number of frames
/// rather than pumpAndSettle, because a progress indicator on screen never settles.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// The labels in the semantics tree, which is what a screen reader reaches. The tree is walked here rather
/// than searched with bySemanticsLabel: that finder reads each render object's cached semantics node, and
/// the cache of a subtree that ExcludeSemantics has dropped is left behind, so the finder still matches it.
List<String> _reachableLabels(WidgetTester tester) {
  final labels = <String>[];
  void visit(SemanticsNode node) {
    if (node.label.isNotEmpty) labels.add(node.label);
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  final root = tester.binding.renderViews.firstOrNull?.owner?.semanticsOwner?.rootSemanticsNode;
  if (root != null) visit(root);
  return labels;
}

Future<void> _pumpApp(WidgetTester tester, FakeEngineHost host, {required Platform platform}) {
  return tester.pumpWidget(
    HoleBridgeApp(host: host, store: HostStore(_MemoryBackend()), platform: platform),
  );
}

void main() {
  testWidgets('starts the engine host once at app start', (tester) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.android);
    await _settle(tester);

    expect(host.calls, ['start'], reason: 'the engine starts once, at app start');
  });

  testWidgets('shows the first-run screen (add a host) with an empty store', (tester) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.android);
    await _settle(tester);

    expect(
      find.byType(AddHostScreen),
      findsOneWidget,
      reason: 'a fresh install opens on the add-host screen',
    );
  });

  testWidgets('a paused event on Android with VPN off reaches the engine as a suspend', (
    tester,
  ) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.android);
    await _settle(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _settle(tester);

    expect(host.calls, [
      'start',
      'suspend',
    ], reason: 'Android with VPN off suspends the engine in the background');
  });

  testWidgets('the lifecycle observer is removed on teardown', (tester) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.android);
    await _settle(tester);

    await tester.pumpWidget(const SizedBox());
    await _settle(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _settle(tester);

    expect(host.calls, [
      'start',
    ], reason: 'after teardown a paused event must not reach the engine');
  });

  testWidgets('a failed start shows the engine-down error, and its retry starts the engine again', (
    tester,
  ) async {
    final host = FakeEngineHost()..failNextStart = true;
    await _pumpApp(tester, host, platform: Platform.desktop);
    await _settle(tester);

    expect(find.text('HB-ENGINE-DOWN'), findsOneWidget);
    expect(find.byType(AddHostScreen), findsNothing);

    await tester.tap(find.text('Retry'));
    await _settle(tester);

    expect(host.calls, ['start', 'start'], reason: 'the retry starts the engine a second time');
    expect(find.text('HB-ENGINE-DOWN'), findsNothing);
    expect(find.byType(AddHostScreen), findsOneWidget);
  });

  testWidgets(
    'a failed restart after a crash shows the engine-down error, and its retry restarts the engine',
    (tester) async {
      final host = FakeEngineHost();
      await _pumpApp(tester, host, platform: Platform.desktop);
      await _settle(tester);
      expect(find.byType(AddHostScreen), findsOneWidget);

      host.failNextStart = true;
      host.crash();
      await _settle(tester);

      expect(host.calls, ['start', 'stop', 'start']);
      expect(find.text('HB-ENGINE-DOWN'), findsOneWidget);

      await tester.tap(find.text('Retry'));
      await _settle(tester);

      expect(host.calls, ['start', 'stop', 'start', 'stop', 'start']);
      expect(find.text('HB-ENGINE-DOWN'), findsNothing);
      expect(find.byType(AddHostScreen), findsOneWidget);
    },
  );

  testWidgets('the add-host screen links to Settings, and the link opens the settings screen', (
    tester,
  ) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.desktop);
    await _settle(tester);
    expect(find.byType(SettingsScreen), findsNothing);

    await tester.tap(find.byTooltip('Settings'));
    await _settle(tester);

    expect(find.byType(SettingsScreen), findsOneWidget);
  });

  testWidgets('the host screen links to Settings, and the link opens the settings screen', (
    tester,
  ) async {
    final store = HostStore(_MemoryBackend());
    await tester.runAsync(() => store.addHost(name: 'living-room', key: _keyA, appKey: _appKey));
    final host = FakeEngineHost();
    // The engine refuses the connect the host screen sends at once, as the host screen's tests do, so no
    // request is left waiting on a timer.
    host.onRequest = (request) =>
        host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
    await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.desktop));
    await _settle(tester);
    expect(find.byType(HostScreen), findsOneWidget);

    await tester.tap(find.byTooltip('Settings'));
    await _settle(tester);

    expect(find.byType(SettingsScreen), findsOneWidget);
  });

  testWidgets('Settings links to Diagnostics, which opens the diagnostics screen', (tester) async {
    final host = FakeEngineHost();
    await _pumpApp(tester, host, platform: Platform.desktop);
    await _settle(tester);
    await tester.tap(find.byTooltip('Settings'));
    await _settle(tester);

    await tester.tap(find.text('Diagnostics'));
    await _settle(tester);

    expect(find.byType(DiagnosticsScreen), findsOneWidget);
  });

  testWidgets(
    'a failed restart shows the engine-down error with Retry above Settings, and Retry clears it',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final host = FakeEngineHost();
      await _pumpApp(tester, host, platform: Platform.desktop);
      await _settle(tester);
      await tester.tap(find.byTooltip('Settings'));
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsOneWidget);

      host.failNextStart = true;
      host.crash();
      await _settle(tester);

      expect(host.calls, ['start', 'stop', 'start']);
      expect(find.text('HB-ENGINE-DOWN'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
      expect(
        _reachableLabels(tester).where((label) => label.contains('Diagnostics')),
        isEmpty,
        reason: 'the screen under the engine-down screen is not reachable by a screen reader',
      );
      expect(find.bySemanticsLabel('Retry'), findsOneWidget);
      expect(
        Focus.of(tester.element(find.text('Retry'))).hasPrimaryFocus,
        isTrue,
        reason: 'the remote lands on Retry, not on a control of the settings screen under it',
      );

      await tester.tap(find.text('Diagnostics'), warnIfMissed: false);
      await _settle(tester);
      expect(
        find.byType(DiagnosticsScreen),
        findsNothing,
        reason: 'the engine-down screen covers the settings route, so a tap under it does nothing',
      );

      await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
      await _settle(tester);

      expect(host.calls, ['start', 'stop', 'start', 'stop', 'start']);
      expect(find.text('HB-ENGINE-DOWN'), findsNothing);
      expect(
        find.byType(SettingsScreen),
        findsOneWidget,
        reason: 'once the restart works the settings screen is back',
      );
      expect(
        _reachableLabels(tester).where((label) => label.contains('Diagnostics')),
        isNotEmpty,
        reason: 'the settings screen is back in the semantics tree once the engine runs',
      );
      semantics.dispose();
    },
  );

  testWidgets(
    'arrow-down from the relay key field moves focus to Save, through the app TvFocusScope',
    (tester) async {
      final host = FakeEngineHost();
      await _pumpApp(tester, host, platform: Platform.desktop);
      await _settle(tester);
      await tester.tap(find.byTooltip('Settings'));
      await _settle(tester);
      expect(find.byType(SettingsScreen), findsOneWidget);

      final relayField = find.byKey(const Key('relay-key-field'));
      await tester.tap(relayField);
      await tester.pump();
      final fieldFocus = tester
          .widget<EditableText>(
            find.descendant(of: relayField, matching: find.byType(EditableText)),
          )
          .focusNode;
      expect(
        fieldFocus.hasPrimaryFocus,
        isTrue,
        reason: 'the relay key field has focus to start with',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();

      expect(
        fieldFocus.hasPrimaryFocus,
        isFalse,
        reason: 'arrow-down leaves the single-line text field',
      );
      expect(
        Focus.of(tester.element(find.text('Save'))).hasPrimaryFocus,
        isTrue,
        reason: 'arrow-down from the relay key field reaches Save, the control below it',
      );
    },
  );

  group('Open on a web service', () {
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');

    /// The flags of each launch of the system browser, as the mock handler records them.
    final launchFlags = <String>[];

    /// A store with the host living-room, whose services are a https web service and a http one.
    /// A third one, misc, is of kind unknown: its tile has Try opening, not Open.
    Future<HostStore> storeWithWebServices(WidgetTester tester) async {
      final store = HostStore(_MemoryBackend());
      await tester.runAsync(() async {
        final added = await store.addHost(name: 'living-room', key: _keyA, appKey: _appKey);
        await store.saveServices(added.id, ['web', 'jellyfin', 'misc']);
        await store.saveServiceKinds(added.id, {'web': 1, 'jellyfin': 2, 'misc': 0});
      });
      return store;
    }

    /// The Open button of the tile of [service].
    Finder openOf(String service) => find.descendant(
      of: find.ancestor(of: find.text(service), matching: find.byType(ServiceTile)),
      matching: find.widgetWithText(TextButton, 'Open'),
    );

    /// The Try opening button of the tile of [service].
    Finder tryOpeningOf(String service) => find.descendant(
      of: find.ancestor(of: find.text(service), matching: find.byType(ServiceTile)),
      matching: find.widgetWithText(TextButton, 'Try opening'),
    );

    /// Starts the app on a host with its three services bound to their ports, and records the URLs the app
    /// asks the system browser to open. The engine refuses the host screen's connect, so the ports come
    /// from a services event, as they do once a session is up.
    /// misc, a third service of kind unknown, is bound to port 9100 as well.
    Future<List<String>> startWithBoundServices(WidgetTester tester) async {
      final launched = <String>[];
      launchFlags.clear();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (call) async {
        if (call.method == 'launch') {
          launched.add((call.arguments as Map)['url'] as String);
          final args = call.arguments as Map;
          launchFlags.add(
            'useWebView=${args['useWebView']} '
            'useSafariVC=${args['useSafariVC']} '
            'universalLinksOnly=${args['universalLinksOnly']}',
          );
        }
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, null),
      );

      final store = await storeWithWebServices(tester);
      final host = FakeEngineHost();
      host.onRequest = (request) =>
          host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
      await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.desktop));
      await _settle(tester);
      expect(find.byType(HostScreen), findsOneWidget);

      host.deliver(
        encode(
          ServicesEvent(
            host: 'living-room',
            list: const [
              ServiceEntry(name: 'web', kind: 1),
              ServiceEntry(name: 'jellyfin', kind: 2),
              ServiceEntry(name: 'misc', kind: 0),
            ],
            ports: const [
              PortBinding(service: 'web', port: 8443),
              PortBinding(service: 'jellyfin', port: 8096),
              PortBinding(service: 'misc', port: 9100),
            ],
          ),
        ),
      );
      await _settle(tester);
      return launched;
    }

    testWidgets('Open on the https service opens its local address in the system browser', (
      tester,
    ) async {
      final launched = await startWithBoundServices(tester);

      await tester.tap(openOf('web'));
      await tester.pumpAndSettle();

      expect(find.byType(BrowserScreen), findsOneWidget, reason: 'Open shows the browser screen');
      expect(launched, [
        'https://127.0.0.1:8443/',
      ], reason: 'the system browser gets the local https address');
      expect(launchFlags, [
        'useWebView=false useSafariVC=false universalLinksOnly=false',
      ], reason: 'the system browser is launched as an external application');
    });

    testWidgets('Open on the http service opens its local address over http', (tester) async {
      final launched = await startWithBoundServices(tester);

      await tester.tap(openOf('jellyfin'));
      await tester.pumpAndSettle();

      expect(find.byType(BrowserScreen), findsOneWidget, reason: 'Open shows the browser screen');
      expect(launched, [
        'http://127.0.0.1:8096/',
      ], reason: 'the system browser gets the local http address');
      expect(launchFlags, [
        'useWebView=false useSafariVC=false universalLinksOnly=false',
      ], reason: 'the system browser is launched as an external application');
    });

    testWidgets(
      'Try opening on the unknown service opens its https address in the system browser',
      (tester) async {
        final launched = await startWithBoundServices(tester);

        await tester.tap(tryOpeningOf('misc'));
        await tester.pumpAndSettle();

        expect(
          find.byType(BrowserScreen),
          findsOneWidget,
          reason: 'Try opening shows the browser screen',
        );
        expect(launched, [
          'https://127.0.0.1:9100/',
        ], reason: 'Try opening starts on https, the system browser gets the local https address');
        expect(launchFlags, [
          'useWebView=false useSafariVC=false universalLinksOnly=false',
        ], reason: 'the system browser is launched as an external application');
      },
    );
  });

  group('TV', () {
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');

    /// Records the URLs the app asks the system browser to open, for the rest of the test.
    void recordLaunches(WidgetTester tester, List<String> launched) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (call) async {
        if (call.method == 'launch') launched.add((call.arguments as Map)['url'] as String);
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, null),
      );
    }

    /// The Open button of the tile of [service].
    Finder openOf(String service) => find.descendant(
      of: find.ancestor(of: find.text(service), matching: find.byType(ServiceTile)),
      matching: find.widgetWithText(TextButton, 'Open'),
    );

    /// Starts the app on the stored host living-room, whose service web is bound to port 8443. The
    /// engine refuses the host screen's connect, so the port comes from a services event.
    Future<void> startWithWebService(
      WidgetTester tester, {
      required Future<bool> Function() detectTv,
    }) async {
      final store = HostStore(_MemoryBackend());
      await tester.runAsync(() async {
        final added = await store.addHost(name: 'living-room', key: _keyA, appKey: _appKey);
        await store.saveServices(added.id, ['web']);
        await store.saveServiceKinds(added.id, {'web': 1});
      });
      final host = FakeEngineHost();
      host.onRequest = (request) =>
          host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
      await tester.pumpWidget(
        HoleBridgeApp(host: host, store: store, platform: Platform.desktop, detectTv: detectTv),
      );
      await _settle(tester);
      host.deliver(
        encode(
          ServicesEvent(
            host: 'living-room',
            list: const [ServiceEntry(name: 'web', kind: 1)],
            ports: const [PortBinding(service: 'web', port: 8443)],
          ),
        ),
      );
      await _settle(tester);
    }

    testWidgets('on a TV, Open shows the address and starts no browser', (tester) async {
      final launched = <String>[];
      recordLaunches(tester, launched);
      await startWithWebService(tester, detectTv: () async => true);

      await tester.tap(openOf('web'));
      await tester.pumpAndSettle();

      expect(find.byType(BrowserScreen), findsOneWidget);
      expect(find.text('Address of this service:'), findsOneWidget);
      expect(find.text('https://127.0.0.1:8443/'), findsOneWidget);
      expect(
        launched,
        isEmpty,
        reason: 'a TV with no WebView shows the address and opens no browser',
      );
    });

    testWidgets('off a TV, Open still launches the system browser', (tester) async {
      final launched = <String>[];
      recordLaunches(tester, launched);
      await startWithWebService(tester, detectTv: () async => false);

      await tester.tap(openOf('web'));
      await tester.pumpAndSettle();

      expect(launched, ['https://127.0.0.1:8443/']);
    });

    /// Starts the app with an empty store, so the first screen is the add-host screen.
    Future<void> startWithEmptyStore(WidgetTester tester, Future<bool> Function() detectTv) async {
      await tester.pumpWidget(
        HoleBridgeApp(
          host: FakeEngineHost(),
          store: HostStore(_MemoryBackend()),
          platform: Platform.desktop,
          detectTv: detectTv,
        ),
      );
      await _settle(tester);
    }

    testWidgets('on a TV the add-host screen shows Add from phone', (tester) async {
      await startWithEmptyStore(tester, () async => true);

      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(find.text('Add from phone'), findsOneWidget);
    });

    testWidgets('off a TV the add-host screen has no Add from phone', (tester) async {
      await startWithEmptyStore(tester, () async => false);

      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(find.text('Add from phone'), findsNothing);
    });

    testWidgets('a detection that throws leaves the add-host screen without Add from phone', (
      tester,
    ) async {
      await startWithEmptyStore(tester, () => Future<bool>.error(StateError('no channel')));

      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(find.text('Add from phone'), findsNothing);
    });

    testWidgets('a detection that never answers gives up after 2 s, without Add from phone', (
      tester,
    ) async {
      final never = Completer<bool>();
      await tester.pumpWidget(
        HoleBridgeApp(
          host: FakeEngineHost(),
          store: HostStore(_MemoryBackend()),
          platform: Platform.desktop,
          detectTv: () => never.future,
        ),
      );
      await tester.pump(const Duration(seconds: 3));
      await _settle(tester);

      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(find.text('Add from phone'), findsNothing);
    });

    testWidgets('on a TV the add-host route, pushed from a host list, shows Add from phone', (
      tester,
    ) async {
      final store = HostStore(_MemoryBackend());
      await tester.runAsync(() => store.addHost(name: 'living-room', key: _keyA, appKey: _appKey));
      final host = FakeEngineHost();
      // The engine refuses the connect the host screen sends at once, so no request waits on a timer.
      host.onRequest = (request) =>
          host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
      await tester.pumpWidget(
        HoleBridgeApp(
          host: host,
          store: store,
          platform: Platform.desktop,
          detectTv: () async => true,
        ),
      );
      await _settle(tester);

      tester.state<NavigatorState>(find.byType(Navigator).first).pushNamed<void>('/add-host');
      await _settle(tester);

      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(find.text('Add from phone'), findsOneWidget);
    });

    testWidgets(
      'on a TV, Add from phone shows the code as a QR code, and Back cancels the handoff',
      (tester) async {
        final host = FakeEngineHost();
        // Every request is answered ok, as the engine answers handoff.listen and handoff.cancel.
        host.onRequest = (request) => host.deliver(encode(IpcReply(id: request.id, ok: true)));
        await tester.pumpWidget(
          HoleBridgeApp(
            host: host,
            store: HostStore(_MemoryBackend()),
            platform: Platform.desktop,
            detectTv: () async => true,
          ),
        );
        await _settle(tester);

        await tester.tap(find.text('Add from phone'));
        await _settle(tester);
        expect(host.requestsOf<HandoffListenRequest>(), hasLength(1));

        // A test link of the shape of docs/architecture.md, with test values only.
        final link =
            'https://holebridge.app/h#1.${List.filled(32, 'b3').join()}.'
            '${List.filled(16, 'c7').join()}.49152.192.0.2.10';
        host.deliver(encode(HandoffCodeEvent(link: link)));
        await _settle(tester);
        expect(find.byType(QrImageView), findsOneWidget, reason: 'the code is drawn as a QR code');

        await tester.binding.handlePopRoute();
        await _settle(tester);
        await tester.pump(const Duration(seconds: 1));

        expect(host.requestsOf<HandoffCancelRequest>(), hasLength(1));
      },
    );
  });
}
