// The app root (lib/src/app.dart, run by lib/main.dart). It starts the engine once, registers the engine
// lifecycle after the start, shows the first screen, and on teardown removes the lifecycle and disposes
// the controller. The engine is a FakeEngineHost, so every host call is recorded in order.
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app.dart';
import 'package:holebridge/src/browser/browser_screen.dart';
import 'package:holebridge/src/browser/profiles.dart';
import 'package:holebridge/src/browser/webview_profile.dart';
import 'package:holebridge/src/desktop/tray.dart';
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

class _Window extends Fake implements DesktopWindow {
  @override
  Stream<void> get closeRequests => const Stream.empty();
}

class _NoLogin extends Fake implements LaunchAtStartup {}

class _Tray implements TrayIcon {
  final List<List<String>> menus = [];

  @override
  Stream<String> get selections => const Stream.empty();

  @override
  Future<void> show() async {}

  @override
  Future<void> setMenu(List<TrayMenuItem> items) async => menus.add([for (final item in items) item.label]);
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

  testWidgets('a locked password store shows its own error, and Retry reads it again', (tester) async {
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    var locked = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (locked) throw PlatformException(code: 'KeyringLocked');
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final host = FakeEngineHost();
    addTearDown(host.close);
    final store = HostStore(SecureStorageBackend());
    await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.desktop));
    await _settle(tester);
    expect(find.text('HB-STORE-UNAVAILABLE'), findsOneWidget);
    expect(find.text('HB-ENGINE-DOWN'), findsNothing);

    locked = false;
    await tester.tap(find.text('Retry'));
    await _settle(tester);
    expect(find.byType(AddHostScreen), findsOneWidget);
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

  testWidgets('on desktop the tray lists the hosts with their routes, and follows them', (tester) async {
    final store = HostStore(_MemoryBackend());
    await tester.runAsync(() => store.addHost(name: 'living-room', key: _keyA, appKey: _appKey));
    final host = FakeEngineHost();
    host.onRequest = (request) =>
        host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
    final tray = _Tray();
    final shell = DesktopShell(window: _Window(), tray: tray, launchAtStartup: _NoLogin(), engine: host);
    await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.desktop, desktop: shell));
    await _settle(tester);
    expect(tray.menus.last, contains('living-room'));

    host.deliver(encode(const RouteEvent(host: 'living-room', route: 'direct')));
    await _settle(tester);
    expect(tray.menus.last.join(), contains('direct'));

    final sent = tray.menus.length;
    host.deliver(encode(const RouteEvent(host: 'living-room', route: 'direct')));
    await _settle(tester);
    expect(tray.menus, hasLength(sent), reason: 'an unchanged list does not replace a menu that may be open');
  });

  group('the Hosts screen', () {
    late HostStore store;
    late FakeEngineHost host;

    /// Lets a removal or a rename finish: the store was first written in runAsync, so its next write is queued there.
    Future<void> settleStore(WidgetTester tester) async {
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    /// The app on the screen of the first of [names], with Hosts opened from there.
    Future<void> openHosts(WidgetTester tester, List<String> names) async {
      store = HostStore(_MemoryBackend());
      await tester.runAsync(() async {
        for (final (i, name) in names.indexed) {
          await store.addHost(name: name, key: [_keyA, 'HJKMNPQRS'][i], appKey: _appKey);
        }
      });
      host = FakeEngineHost();
      host.onRequest = (request) => host.deliver(
        encode(
          request is ConnectRequest
              ? IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')
              : IpcReply(id: request.id, ok: true),
        ),
      );
      await tester.pumpWidget(HoleBridgeApp(host: host, store: store, platform: Platform.desktop));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Hosts'));
      await tester.pumpAndSettle();
    }

    testWidgets('lists the hosts, opens one, and leads to Add host', (tester) async {
      await openHosts(tester, ['living-room', 'office']);
      expect(find.widgetWithText(ListTile, 'living-room'), findsOneWidget);
      expect(find.textContaining(_keyA), findsNothing);

      await tester.tap(find.text('office'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(AppBar, 'office'), findsOneWidget);
      expect(host.requestsOf<ConnectRequest>().last.host, 'office');

      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add host'));
      await tester.pumpAndSettle();
      expect(find.byType(AddHostScreen), findsOneWidget);
    });

    testWidgets('removes a host after a question, and opens what is left', (tester) async {
      await openHosts(tester, ['living-room', 'office']);
      await tester.tap(find.byTooltip('Remove living-room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await tester.runAsync(store.hosts), hasLength(2));
      expect(host.requestsOf<CloseRequest>(), isEmpty);

      await tester.tap(find.byTooltip('Remove living-room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove'));
      await settleStore(tester);
      expect(host.requestsOf<CloseRequest>().map((close) => close.host), ['living-room']);
      expect(find.widgetWithText(AppBar, 'office'), findsOneWidget);
      expect(find.byType(BackButton), findsNothing, reason: "the removed host's screen is gone");

      await tester.tap(find.byTooltip('Hosts'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Remove office'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove'));
      await settleStore(tester);
      expect(find.byType(AddHostScreen), findsOneWidget);
      expect(await tester.runAsync(store.hosts), isEmpty);
    });

    testWidgets('renames a host, and refuses a name that is empty or in use', (tester) async {
      await openHosts(tester, ['living-room', 'office']);
      await tester.tap(find.byTooltip('Rename office'));
      await tester.pumpAndSettle();
      for (final (typed, error) in [
        (' ', 'Use at least one letter from A to Z or a digit.'),
        ('Living Room', 'Another host has this name.'),
      ]) {
        await tester.enterText(find.byType(TextField), typed);
        await tester.tap(find.text('Save'));
        await tester.pump();
        expect(find.text(error), findsOneWidget);
      }
      expect(host.requestsOf<CloseRequest>(), isEmpty);

      await tester.enterText(find.byType(TextField), ' Den ');
      await tester.tap(find.text('Save'));
      await settleStore(tester);
      expect(find.widgetWithText(ListTile, 'Den'), findsOneWidget);
      expect(host.requestsOf<CloseRequest>().single.host, 'office');
      expect(host.requestsOf<ConnectRequest>().last.host, 'Den');
    });

    testWidgets('is usable with the arrows and select of a TV remote', (tester) async {
      await openHosts(tester, ['living-room']);
      String? focused() => primaryFocus?.context?.findAncestorWidgetOfExactType<Tooltip>()?.message;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focused(), 'Rename living-room');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focused(), 'Remove living-room');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(AddHostScreen), findsOneWidget);
    });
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

  testWidgets('arrow-down leaves a text field, through the app TvFocusScope', (tester) async {
    await _pumpApp(tester, FakeEngineHost(), platform: Platform.desktop);
    await _settle(tester);
    await tester.tap(find.byType(TextField).last);
    await tester.pump();
    final field = tester.widget<EditableText>(find.byType(EditableText).last).focusNode;
    expect(field.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    expect(field.hasPrimaryFocus, isFalse);
    expect(primaryFocus?.context?.findAncestorWidgetOfExactType<FilledButton>(), isNotNull);
  });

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
    Future<List<String>> startWithBoundServices(
      WidgetTester tester, {
      Platform platform = Platform.desktop,
      WebViewFactory? createWebView,
      Profiles? profiles,
      Future<WebViewProbe> Function()? probe,
      Future<bool> Function(Uri url)? launchExternal,
      Future<bool> Function()? detectTv,
    }) async {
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
      host.onRequest = (request) {
        if (request is VpnStartRequest) {
          host.deliver(encode(const VpnEvent(port: 41000, addresses: [])));
          host.deliver(encode(IpcReply(id: request.id, ok: true)));
          return;
        }
        host.deliver(encode(IpcReply(id: request.id, ok: false, code: 'HB-VERSION-MISMATCH')));
      };
      await tester.pumpWidget(
        HoleBridgeApp(
          host: host,
          store: store,
          platform: platform,
          createWebView: createWebView,
          profiles: profiles,
          webViewProbe: probe,
          launchExternal: launchExternal,
          detectTv: detectTv,
        ),
      );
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

    group('with the WebView adapter', () {
      const separate = WebViewProbe(webViewAvailable: true, perServiceStorage: true);
      const shared = WebViewProbe(webViewAvailable: true, perServiceStorage: false);
      const none = WebViewProbe(webViewAvailable: false, perServiceStorage: false);
      const loginWarning =
          'Every service on this host uses 127.0.0.1 in one shared browser store, so logins can collide between services.';

      late _FakeWebViews views;
      late _FakeProfiles profiles;
      late List<Uri> external;

      setUp(() {
        views = _FakeWebViews();
        profiles = _FakeProfiles();
        external = [];
      });

      Future<void> start(WidgetTester tester, WebViewProbe Function() probe, {bool tv = false, Platform platform = Platform.desktop}) async {
        final launched = await startWithBoundServices(
          tester,
          platform: platform,
          createWebView: views.create,
          profiles: profiles,
          probe: () async => probe(),
          launchExternal: (url) async {
            external.add(url);
            return true;
          },
          detectTv: () async => tv,
        );
        expect(launched, isEmpty, reason: 'the url_launcher channel is not used through the seam');
      }

      testWidgets('T1: separate mode opens the https service in its own profile, not the system browser', (
        tester,
      ) async {
        await start(tester, () => separate);

        await tester.tap(openOf('web'));
        await tester.pumpAndSettle();

        expect(profiles.asked, hasLength(1));
        expect(views.profiles, [profiles.asked.single], reason: 'the factory gets the profile Profiles gave');
        expect(views.loads, [Uri.parse('https://127.0.0.1:8443/')]);
        expect(external, isEmpty);
      });

      testWidgets('T2: separate mode opens the http service over http', (tester) async {
        await start(tester, () => separate);

        await tester.tap(openOf('jellyfin'));
        await tester.pumpAndSettle();

        expect(views.loads, [Uri.parse('http://127.0.0.1:8096/')]);
      });

      testWidgets('T3: separate mode, Try opening starts on https', (tester) async {
        await start(tester, () => separate);

        await tester.tap(tryOpeningOf('misc'));
        await tester.pumpAndSettle();

        expect(views.loads.first, Uri.parse('https://127.0.0.1:9100/'));
      });

      testWidgets('T7: shared mode opens the page with no profile and the login warning', (tester) async {
        await start(tester, () => shared);

        await tester.tap(openOf('web'));
        await tester.pumpAndSettle();

        expect(views.profiles, [null]);
        expect(profiles.asked, isEmpty);
        expect(find.text(loginWarning), findsOneWidget);
        expect(external, isEmpty);
      });

      testWidgets('T8: no WebView: the system browser on a phone', (tester) async {
        await start(tester, () => none);

        await tester.tap(openOf('web'));
        await tester.pumpAndSettle();

        expect(external, [Uri.parse('https://127.0.0.1:8443/')]);
        expect(views.loads, isEmpty);
      });

      testWidgets('T8: no WebView on a TV: the address only, nothing starts', (tester) async {
        await start(tester, () => none, tv: true);

        await tester.tap(openOf('web'));
        await tester.pumpAndSettle();

        expect(find.text('Address of this service:'), findsOneWidget);
        expect(external, isEmpty);
        expect(views.loads, isEmpty);
      });

      testWidgets(
        'T9: Linux and Windows open the system browser whatever the probe says',
        (tester) async {
          final probe = defaultTargetPlatform == TargetPlatform.linux ? separate : none;
          await start(tester, () => probe);

          await tester.tap(openOf('web'));
          await tester.pumpAndSettle();

          expect(external, [Uri.parse('https://127.0.0.1:8443/')]);
          expect(views.loads, isEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.linux),
      );

      testWidgets(
        'T9: Windows without a WebView opens the system browser',
        (tester) async {
          await start(tester, () => none);

          await tester.tap(openOf('web'));
          await tester.pumpAndSettle();

          expect(external, [Uri.parse('https://127.0.0.1:8443/')]);
          expect(views.loads, isEmpty);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.windows),
      );

      testWidgets('the app follows a VPN that runs when it opens, and one that ends while it is away', (tester) async {
        const vpn = MethodChannel('holebridge/vpn');
        final messenger = tester.binding.defaultBinaryMessenger;
        var running = true;
        messenger.setMockMethodCallHandler(
          vpn,
          (call) async => switch (call.method) {
            'status' => {'consent': true, 'running': running},
            'dnsServers' => <String>[],
            _ => null,
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));
        await start(tester, () => none, platform: Platform.android);
        // The engine's events are real ones, and following the VPN takes a few of them.
        Future<void> settle() async {
          for (var i = 0; i < 5; i++) {
            await tester.runAsync(() => Future<void>.delayed(Duration.zero));
            await tester.pumpAndSettle();
          }
        }

        await settle();
        bool vpnMode() => tester.widget<HostScreen>(find.byType(HostScreen)).vpnMode;
        expect(vpnMode(), isTrue, reason: 'opened with the VPN running');

        running = false;
        for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await settle();
        expect(vpnMode(), isFalse, reason: 'the VPN ended while the app was away');
      }, variant: TargetPlatformVariant.only(TargetPlatform.android));

      // Android keeps the app itself out of its own VPN, so the app's WebView cannot resolve a VPN name. Any other
      // app can, so the system browser gets the name.
      for (final (probe, inApp) in [(separate, true), (shared, true), (none, false)]) {
        testWidgets(
          'with VPN mode on, Open uses the ${inApp ? 'local address in the app' : 'VPN name in the system browser'}'
          '${probe.perServiceStorage ? ', with separate storage' : ''}',
          (tester) async {
            const vpn = MethodChannel('holebridge/vpn');
            final messenger = tester.binding.defaultBinaryMessenger;
            messenger.setMockMethodCallHandler(
              vpn,
              (call) async => switch (call.method) {
                'prepare' => true,
                'dnsServers' => <String>[],
                _ => null,
              },
            );
            addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));
            await start(tester, () => probe);
            await tester.tap(find.byTooltip('Settings'));
            await tester.pumpAndSettle();
            await tester.tap(find.byKey(const Key('vpn-mode-switch')));
            await _settle(tester);
            await tester.runAsync(() => Future<void>.delayed(Duration.zero)); // the engine's event is a real one
            await tester.pumpAndSettle();
            await tester.pageBack();
            await tester.pumpAndSettle();
            expect(
              tester.widget<HostScreen>(find.byType(HostScreen)).vpnMode,
              isTrue,
              reason: 'the host screen follows the switch, so Copy address copies the name',
            );

            await tester.tap(openOf('web'));
            await tester.pumpAndSettle();

            expect(views.loads, [if (inApp) Uri.parse('https://127.0.0.1:8443/')]);
            expect(external, [if (!inApp) Uri.parse('https://web.living-room.internal/')]);
          },
        );
      }

      testWidgets('T10: a probe that throws counts as no WebView', (tester) async {
        await start(tester, () => throw StateError('probe failed'));

        await tester.tap(openOf('web'));
        await tester.pumpAndSettle();

        expect(external, [Uri.parse('https://127.0.0.1:8443/')]);
        expect(views.loads, isEmpty);
      });
    });
  });

  group('the default store profiles', () {
    test('T4 and T5: openStoreProfile keeps services apart, is stable, and reveals nothing', () async {
      final store = HostStore(_MemoryBackend());
      final host = await store.addHost(name: 'living-room', key: _keyA, appKey: _appKey);
      String id(String service) => '${host.id.length}:${host.id}/$service';

      final web = await openStoreProfile(id('web'), platform: TargetPlatform.android);
      expect(web, isNot(await openStoreProfile(id('jellyfin'), platform: TargetPlatform.android)));
      expect(web, await openStoreProfile(id('web'), platform: TargetPlatform.android));
      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        final value = (await openStoreProfile(id('web'), platform: platform)) as String;
        expect(value, isNot(contains(host.id)), reason: '$platform');
        expect(value, isNot(contains(_keyA)), reason: '$platform');
      }
    });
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

    testWidgets('on a TV the focused control has a ring before any key is pressed', (tester) async {
      addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
      await tester.pumpWidget(
        HoleBridgeApp(
          host: FakeEngineHost(),
          store: HostStore(_MemoryBackend()),
          platform: Platform.android,
          detectTv: () async => true,
        ),
      );
      await _settle(tester);
      final button = find.widgetWithText(FilledButton, 'Add from phone');
      final material = find.descendant(of: button, matching: find.byType(Material)).first;
      final side = (tester.widget<Material>(material).shape! as OutlinedBorder).side;
      expect(side.style == BorderStyle.solid && side.width >= 3, isTrue, reason: 'the ring of tvFocusTheme');
    });

    testWidgets('A1: the browser screen knows whether it runs on a TV', (tester) async {
      await startWithWebService(tester, detectTv: () async => true);
      await tester.tap(openOf('web'));
      await tester.pumpAndSettle();
      expect(tester.widget<BrowserScreen>(find.byType(BrowserScreen)).isTv, isTrue);
    });

    testWidgets('A1: off a TV the browser screen is not in TV mode', (tester) async {
      recordLaunches(tester, <String>[]);
      await startWithWebService(tester, detectTv: () async => false);
      await tester.tap(openOf('web'));
      await tester.pumpAndSettle();
      expect(tester.widget<BrowserScreen>(find.byType(BrowserScreen)).isTv, isFalse);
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
            'https://holebridge.loable.tech/h#1.${List.filled(32, 'b3').join()}.'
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

/// The app's WebView factory in the tests: records the profile of each view and every load.
class _FakeWebViews {
  final List<Object?> profiles = [];
  final List<Uri> loads = [];

  BrowserWebView create(Object? profile, WebViewHandlers handlers) {
    profiles.add(profile);
    return _FakeWebView(loads);
  }
}

class _FakeWebView implements BrowserWebView {
  _FakeWebView(this.loads);

  final List<Uri> loads;

  @override
  Widget build(BuildContext context) => const SizedBox(key: ValueKey('fake-webview'));

  @override
  Future<void> load(Uri url) async => loads.add(url);

  @override
  void dispose() {}
}

/// Profiles that hand out a new object per host and service, recording each one.
class _FakeProfiles implements Profiles {
  final List<Object> asked = [];

  @override
  Future<Object> profileFor(String hostId, String service) async {
    final profile = Object();
    asked.add(profile);
    return profile;
  }
}
