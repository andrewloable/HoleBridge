// Widget tests for the browser screen (docs/cli.md#the-app, docs/architecture.md#the-in-app-browser). The
// screen is driven through a fake WebView, a fake profile source and a recorder for the system browser, so
// no WebView package is needed and nothing reaches a network.

import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/app_controller.dart';
import 'package:holebridge/src/browser/browser_mode.dart';
import 'package:holebridge/src/browser/browser_screen.dart';
import 'package:holebridge/src/browser/cert_trust.dart';
import 'package:holebridge/src/browser/origin_map.dart';
import 'package:holebridge/src/browser/profiles.dart';
import 'package:holebridge/src/store/host_store.dart';
import 'package:holebridge/src/store/secure_backend.dart';
import 'package:holebridge/src/tv/cursor_overlay.dart';

/// An in-memory SecureBackend. CertTrust needs a HostStore; no certificate is checked in these tests.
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

const _hostId = 'h1';

// Two fake certificates. Only their bytes are hashed, so they need not be X.509. They are the ASCII of
// 'abc' and 'def'; the fingerprints are their SHA-256, upper-case and colon-separated (the same values
// as test/browser/cert_trust_test.dart).
final _certA = Uint8List.fromList('abc'.codeUnits);
final _certB = Uint8List.fromList('def'.codeUnits);
const _fingerprintA =
    'BA:78:16:BF:8F:01:CF:EA:41:41:40:DE:5D:AE:22:23:B0:03:61:A3:96:17:7A:9C:B4:10:FF:61:F2:00:15:AD';
const _fingerprintB =
    'CB:83:79:AC:20:98:AA:16:50:29:E3:93:8A:51:DA:0B:CE:CF:C0:08:FD:67:95:F4:01:17:86:47:F9:6C:5B:34';

// A valid 9-symbol key and an application key (docs/security.md#the-key). Test values only.
const _keyA = '7KQM4X9TR';
final _appKey = Uint8List(32);

// The two buttons of the certificate dialog (first use and changed certificate alike).
const _accept = ValueKey('cert-trust-accept');
const _reject = ValueKey('cert-trust-reject');

// The host's services as the mapping sees them: a web service on https at 8443 and a Jellyfin on http at
// 8096, bound to local ports 8443 and 5000. The LAN address is a test value.
const _lan = '192.168.1.10';
const _origins = OriginContext(
  lanAddresses: [_lan],
  services: [
    ServiceOrigin(
      name: 'web',
      kind: 'https',
      portHint: 8443,
      origins: [],
      localPort: 8443,
      vpnName: 'web.living-room.internal',
    ),
    ServiceOrigin(
      name: 'jellyfin',
      kind: 'http',
      portHint: 8096,
      origins: [],
      localPort: 5000,
      vpnName: 'jellyfin.living-room.internal',
    ),
  ],
  vpnMode: false,
);

const _web = ServiceView(name: 'web', kind: 'https', port: 8443);
const _jellyfin = ServiceView(name: 'jellyfin', kind: 'http', port: 5000);
const _misc = ServiceView(name: 'misc', kind: 'unknown', port: 5001);

/// A Profiles that records each request and hands back one profile object.
class _FakeProfiles implements Profiles {
  final List<(String, String)> requests = [];
  final Object profile = Object();

  @override
  Future<Object> profileFor(String hostId, String service) async {
    requests.add((hostId, service));
    return profile;
  }
}

/// A Profiles whose store cannot be opened.
class _FailingProfiles extends _FakeProfiles {
  @override
  Future<Object> profileFor(String hostId, String service) async {
    throw StateError('the store cannot be opened');
  }
}

/// A SecureBackend whose reads can be made to fail.
class _FlakyBackend extends _MemoryBackend {
  bool failReads = false;

  @override
  Future<String?> read(String k) async {
    if (failReads) throw StateError('the store cannot be read');
    return super.read(k);
  }
}

/// A Profiles that answers only when the test completes answer.
class _SlowProfiles extends _FakeProfiles {
  final Completer<Object> answer = Completer<Object>();

  @override
  Future<Object> profileFor(String hostId, String service) => answer.future;
}

/// A WebView whose second and later loads fail.
class _FailsAfterFirstLoad implements BrowserWebView {
  _FailsAfterFirstLoad(this.loads);

  final List<Uri> loads;

  @override
  Widget build(BuildContext context) =>
      const SizedBox(key: ValueKey('fake-webview'));

  @override
  Future<void> load(Uri url) async {
    loads.add(url);
    if (loads.length > 1) throw StateError('the platform cannot load this');
  }

  @override
  void dispose() {}
}

/// Records every WebView the screen creates (with its profile and the handlers it was given), every
/// page loaded into any of them, and every URL opened in the system browser.
class _Recorder {
  final List<_FakeWebView> views = [];
  final List<Object?> profiles = [];
  final List<Uri> loads = [];
  int disposed = 0;
  final List<Uri> launched = [];

  BrowserWebView create(Object? profile, WebViewHandlers handlers) {
    profiles.add(profile);
    final view = _FakeWebView(handlers, this);
    views.add(view);
    return view;
  }
}

/// A fake WebView. A test reports the page's events through [handlers].
class _FakeWebView implements BrowserWebView {
  _FakeWebView(this.handlers, this._recorder);

  final WebViewHandlers handlers;
  final _Recorder _recorder;

  @override
  Widget build(BuildContext context) =>
      const SizedBox(key: ValueKey('fake-webview'));

  @override
  Future<void> load(Uri url) async {
    _recorder.loads.add(url);
  }

  @override
  void dispose() {
    _recorder.disposed++;
  }
}

/// A fake WebView that is also the TV cursor's controller: it records the cursor's taps and scrolls.
class _CursorWebView implements BrowserWebView, CursorController {
  final List<Offset> taps = [];
  final List<double> scrolls = [];

  @override
  Widget build(BuildContext context) => const SizedBox(key: ValueKey('fake-webview'));

  @override
  Future<void> load(Uri url) async {}

  @override
  void dispose() {}

  @override
  Future<void> tap(Offset position) async => taps.add(position);

  @override
  Future<void> scroll(double dy, Offset position) async => scrolls.add(dy);
}

/// Pumps the screen for [service] in [mode], with the fakes in [recorder] and [profiles].
Future<void> _pumpScreen(
  WidgetTester tester, {
  required ServiceView service,
  required BrowserMode mode,
  required _Recorder recorder,
  required _FakeProfiles profiles,
  bool tryOpening = false,
  String? vpnName,
  String hostId = _hostId,
  CertTrust? trust,
  bool isTv = false,
  WebViewFactory? createWebView,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: BrowserScreen(
        key: UniqueKey(),
        hostId: hostId,
        service: service,
        mode: mode,
        tryOpening: tryOpening,
        originContext: _origins,
        vpnName: vpnName,
        profiles: profiles,
        trust: trust ?? CertTrust(HostStore(_MemoryBackend())),
        createWebView: createWebView ?? recorder.create,
        launchExternal: (url) async {
          recorder.launched.add(url);
          return true;
        },
        isTv: isTv,
      ),
    ),
  );
  _rethrowCaught(tester);
  await _settle(tester);
}

/// Pumps a few frames, so the screen's async work (the profile lookup, the load) finishes. pumpAndSettle
/// is not used: a loading indicator never settles.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.pump();
    _rethrowCaught(tester);
  }
}

/// Rethrows an error the framework caught while the screen built or ran. The test then stops at that
/// error, instead of failing again on the checks after it (such as a view that was never created).
void _rethrowCaught(WidgetTester tester) {
  final caught = tester.takeException();
  if (caught != null) throw caught;
}

void main() {
  group('BrowserScreen', () {
    testWidgets(
      'Open on an https service loads https://127.0.0.1:<port>/ in a WebView',
      (tester) async {
        final recorder = _Recorder();
        final profiles = _FakeProfiles();

        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: profiles,
        );

        // The service's own storage profile is used for the view.
        expect(profiles.requests, [(_hostId, 'web')]);
        expect(recorder.profiles, [profiles.profile]);
        expect(recorder.views, hasLength(1));
        expect(recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
      },
    );

    testWidgets(
      'Try opening falls back to http:// after a simulated TLS error',
      (tester) async {
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _misc,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          tryOpening: true,
        );
        expect(recorder.loads, [Uri.parse('https://127.0.0.1:5001/')]);

        recorder.views.single.handlers.onTlsFailure(
          Uri.parse('https://127.0.0.1:5001/'),
        );
        await _settle(tester);

        expect(recorder.loads, [
          Uri.parse('https://127.0.0.1:5001/'),
          Uri.parse('http://127.0.0.1:5001/'),
        ]);
      },
    );

    testWidgets('System mode calls url_launcher and shows the warning', (
      tester,
    ) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.system,
        recorder: recorder,
        profiles: _FakeProfiles(),
      );

      expect(recorder.launched, [Uri.parse('https://127.0.0.1:8443/')]);
      // The system browser is not a WebView, so none is created.
      expect(recorder.views, isEmpty);
      expect(find.textContaining('logins can collide'), findsWidgets);
    });

    testWidgets('addressOnly mode shows the address and no WebView', (
      tester,
    ) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _jellyfin,
        mode: BrowserMode.addressOnly,
        recorder: recorder,
        profiles: _FakeProfiles(),
      );

      expect(find.textContaining('127.0.0.1:5000'), findsWidgets);
      expect(recorder.views, isEmpty);
      expect(recorder.launched, isEmpty);
    });

    testWidgets('A mapped navigation is redirected; an unmapped one proceeds', (
      tester,
    ) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _jellyfin,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FakeProfiles(),
      );
      final handlers = recorder.views.single.handlers;
      final firstLoad = Uri.parse('http://127.0.0.1:5000/');
      expect(recorder.loads, [firstLoad]);

      // A link to the service's LAN address at its port hint is cancelled, and the same path and query
      // are loaded at the service's local address instead.
      final redirected = handlers.onNavigation(
        'http://$_lan:8096/web/index.html?page=2',
      );
      await _settle(tester);
      expect(redirected, isFalse);
      expect(recorder.loads, [
        firstLoad,
        Uri.parse('http://127.0.0.1:5000/web/index.html?page=2'),
      ]);

      // A link that maps to no service goes on in the page, and nothing new is loaded.
      final proceeds = handlers.onNavigation('https://example.com/');
      await _settle(tester);
      expect(proceeds, isTrue);
      expect(recorder.loads, hasLength(2));
    });

    testWidgets(
      'a link that Uri.parse rejects opens normally and does not crash',
      (tester) async {
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _jellyfin,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
        );
        final handlers = recorder.views.single.handlers;

        // Uri.parse throws a FormatException on this link (a dot after the port), and Uri.tryParse gives
        // null. The screen must treat it as a link that opens normally, not as an error.
        const link = 'http://192.168.1.10:8096./';
        bool? allowed;
        expect(() => allowed = handlers.onNavigation(link), returnsNormally);
        expect(allowed, isTrue);
        await _settle(tester);

        expect(recorder.loads, [Uri.parse('http://127.0.0.1:5000/')]);
      },
    );

    testWidgets(
      'Open shows the WebView on the screen and no login warning in separate mode',
      (tester) async {
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
        );

        expect(find.byKey(const ValueKey('fake-webview')), findsOneWidget);
        expect(find.textContaining('logins can collide'), findsNothing);
      },
    );

    testWidgets(
      'shared mode uses the default store, shows the WebView and the warning',
      (tester) async {
        final recorder = _Recorder();
        final profiles = _FakeProfiles();

        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.shared,
          recorder: recorder,
          profiles: profiles,
        );

        // No per-service profile is asked for: the view gets the default store (null).
        expect(profiles.requests, isEmpty);
        expect(recorder.profiles, [null]);
        expect(recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
        expect(find.byKey(const ValueKey('fake-webview')), findsOneWidget);
        expect(find.textContaining('logins can collide'), findsWidgets);
      },
    );

    testWidgets('closing the screen disposes the WebView once', (tester) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FakeProfiles(),
      );
      expect(recorder.disposed, 0);

      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await _settle(tester);

      expect(recorder.disposed, 1);
    });

    testWidgets('Open never falls back to http:// after a TLS failure', (
      tester,
    ) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FakeProfiles(),
      );
      expect(recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);

      recorder.views.single.handlers.onTlsFailure(
        Uri.parse('https://127.0.0.1:8443/'),
      );
      await _settle(tester);

      // An https service stays on https: only Try opening may go down to http.
      expect(recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
    });

    testWidgets(
      'with a VPN name, Open and addressOnly use the name and no port',
      (tester) async {
        const name = 'web.living-room.internal';
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          vpnName: name,
        );
        expect(recorder.loads, [Uri.parse('https://$name/')]);

        final addressOnly = _Recorder();
        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.addressOnly,
          recorder: addressOnly,
          profiles: _FakeProfiles(),
          vpnName: name,
        );
        expect(find.textContaining(name), findsWidgets);
        expect(find.textContaining('127.0.0.1'), findsNothing);
        expect(addressOnly.views, isEmpty);
      },
    );

    testWidgets(
      'with no local port bound and no VPN name, nothing is loaded or launched',
      (tester) async {
        const unbound = ServiceView(name: 'web', kind: 'https');

        for (final mode in [
          BrowserMode.separate,
          BrowserMode.shared,
          BrowserMode.system,
        ]) {
          final recorder = _Recorder();
          await _pumpScreen(
            tester,
            service: unbound,
            mode: mode,
            recorder: recorder,
            profiles: _FakeProfiles(),
          );

          // Uri(port: null) would give https://127.0.0.1/, the loopback's own port 443: some other
          // program. The screen says the service is not connected, as the host screen's tile does.
          expect(recorder.views, isEmpty, reason: '$mode');
          expect(recorder.loads, isEmpty, reason: '$mode');
          expect(recorder.launched, isEmpty, reason: '$mode');
          expect(
            find.textContaining('Not connected yet'),
            findsWidgets,
            reason: '$mode',
          );
        }
      },
    );

    testWidgets(
      'Try opening falls back only for the service\'s own https address',
      (tester) async {
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _misc,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          tryOpening: true,
        );
        final firstLoad = Uri.parse('https://127.0.0.1:5001/');
        expect(recorder.loads, [firstLoad]);

        // A TLS failure of another site the page linked to must not move this service to plain http: not
        // another host, and not another port on another host.
        recorder.views.single.handlers.onTlsFailure(
          Uri.parse('https://example.com/'),
        );
        recorder.views.single.handlers.onTlsFailure(
          Uri.parse('https://192.168.1.10:5001/'),
        );
        recorder.views.single.handlers.onTlsFailure(
          Uri.parse('https://127.0.0.1:9999/'),
        );
        await _settle(tester);

        expect(recorder.loads, [firstLoad]);
      },
    );

    testWidgets(
      'with a VPN name, a link to a service maps to its VPN name even when the origin context says VPN mode is off',
      (tester) async {
        const name = 'jellyfin.living-room.internal';
        final recorder = _Recorder();

        await _pumpScreen(
          tester,
          service: _jellyfin,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          vpnName: name,
        );
        final handlers = recorder.views.single.handlers;
        expect(recorder.loads, [Uri.parse('http://$name/')]);

        final redirected = handlers.onNavigation(
          'http://$_lan:8096/web/index.html?page=2',
        );
        await _settle(tester);

        expect(redirected, isFalse);
        expect(
          recorder.loads.last,
          Uri.parse('http://$name/web/index.html?page=2'),
        );
      },
    );

    testWidgets('a store that cannot be opened shows an error and no WebView', (
      tester,
    ) async {
      final recorder = _Recorder();

      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FailingProfiles(),
      );

      expect(recorder.views, isEmpty);
      expect(recorder.loads, isEmpty);
      expect(find.text('Could not open this service.'), findsOneWidget);
    });

    testWidgets(
      'when the system browser cannot be started, the screen says so and shows the address',
      (tester) async {
        final recorder = _Recorder();

        await tester.pumpWidget(
          MaterialApp(
            home: BrowserScreen(
              key: UniqueKey(),
              hostId: _hostId,
              service: _web,
              mode: BrowserMode.system,
              tryOpening: false,
              originContext: _origins,
              vpnName: null,
              profiles: _FakeProfiles(),
              trust: CertTrust(HostStore(_MemoryBackend())),
              createWebView: recorder.create,
              launchExternal: (url) async => false,
            ),
          ),
        );
        _rethrowCaught(tester);
        await _settle(tester);

        expect(
          find.textContaining('Could not open the system browser'),
          findsOneWidget,
        );
        expect(find.textContaining('127.0.0.1:8443'), findsWidgets);
        expect(recorder.views, isEmpty);
      },
    );

    testWidgets('Try opening falls back at most once', (tester) async {
      final recorder = _Recorder();
      await _pumpScreen(
        tester,
        service: _misc,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FakeProfiles(),
        tryOpening: true,
      );
      final handlers = recorder.views.single.handlers;

      handlers.onTlsFailure(Uri.parse('https://127.0.0.1:5001/'));
      await _settle(tester);
      handlers.onTlsFailure(Uri.parse('https://127.0.0.1:5001/'));
      await _settle(tester);

      expect(recorder.loads, [
        Uri.parse('https://127.0.0.1:5001/'),
        Uri.parse('http://127.0.0.1:5001/'),
      ]);
    });

    testWidgets('a page event after the screen closed loads nothing', (
      tester,
    ) async {
      final recorder = _Recorder();
      await _pumpScreen(
        tester,
        service: _jellyfin,
        mode: BrowserMode.separate,
        recorder: recorder,
        profiles: _FakeProfiles(),
        tryOpening: true,
      );
      final handlers = recorder.views.single.handlers;
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await _settle(tester);
      expect(recorder.disposed, 1);
      final loaded = recorder.loads.length;

      // A link to the service's LAN address would be loaded at its local address, and a TLS failure of
      // its own address would fall back to http://. The view is gone, so neither loads anything.
      expect(handlers.onNavigation('http://$_lan:8096/web/'), isFalse);
      handlers.onTlsFailure(Uri.parse('https://127.0.0.1:5000/'));
      await _settle(tester);

      expect(recorder.loads, hasLength(loaded));
    });

    testWidgets(
      'a load that fails after the first one shows the error and throws nothing',
      (tester) async {
        final loads = <Uri>[];
        late WebViewHandlers handlers;
        await tester.pumpWidget(
          MaterialApp(
            home: BrowserScreen(
              key: UniqueKey(),
              hostId: _hostId,
              service: _misc,
              mode: BrowserMode.separate,
              tryOpening: true,
              originContext: _origins,
              vpnName: null,
              profiles: _FakeProfiles(),
              trust: CertTrust(HostStore(_MemoryBackend())),
              createWebView: (profile, h) {
                handlers = h;
                return _FailsAfterFirstLoad(loads);
              },
              launchExternal: (url) async => true,
            ),
          ),
        );
        await _settle(tester);

        handlers.onTlsFailure(Uri.parse('https://127.0.0.1:5001/'));
        await _settle(tester);

        expect(loads, [
          Uri.parse('https://127.0.0.1:5001/'),
          Uri.parse('http://127.0.0.1:5001/'),
        ]);
        expect(find.text('Could not open this service.'), findsOneWidget);
      },
    );

    testWidgets(
      'closing the screen before the profile is ready creates no WebView',
      (tester) async {
        final recorder = _Recorder();
        final profiles = _SlowProfiles();
        await tester.pumpWidget(
          MaterialApp(
            home: BrowserScreen(
              key: UniqueKey(),
              hostId: _hostId,
              service: _web,
              mode: BrowserMode.separate,
              tryOpening: false,
              originContext: _origins,
              vpnName: null,
              profiles: profiles,
              trust: CertTrust(HostStore(_MemoryBackend())),
              createWebView: recorder.create,
              launchExternal: (url) async => true,
            ),
          ),
        );
        await _settle(tester);
        await tester.pumpWidget(const MaterialApp(home: SizedBox()));

        profiles.answer.complete(Object());
        await _settle(tester);

        expect(recorder.views, isEmpty);
        expect(recorder.loads, isEmpty);
      },
    );

    group('certificates', () {
      // A host that exists in the store (a pin needs one), a CertTrust over that store, and a separate
      // mode screen for the https service 'web' on that host.
      Future<
        ({
          HostStore store,
          String hostId,
          CertTrust trust,
          WebViewHandlers handlers,
          _Recorder recorder,
        })
      >
      pumpWeb(WidgetTester tester) async {
        final store = HostStore(_MemoryBackend());
        final host = await store.addHost(
          name: 'NAS',
          key: _keyA,
          appKey: _appKey,
        );
        final trust = CertTrust(store);
        final recorder = _Recorder();
        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          hostId: host.id,
          trust: trust,
        );
        return (
          store: store,
          hostId: host.id,
          trust: trust,
          handlers: recorder.views.single.handlers,
          recorder: recorder,
        );
      }

      // Reports the page's certificate and pumps until the screen has answered or is asking.
      Future<bool?> Function() present(
        WidgetTester tester,
        WebViewHandlers handlers,
        Uint8List cert, {
        bool platformTrusted = false,
      }) {
        bool? result;
        handlers.onCertificate(cert, platformTrusted).then((v) => result = v);
        return () async {
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pump(const Duration(milliseconds: 400));
          return result;
        };
      }

      testWidgets(
        'a certificate with no pin asks with its fingerprint, and Trust pins it',
        (tester) async {
          final env = await pumpWeb(tester);

          final result = present(tester, env.handlers, _certA);

          // Waiting for the user: nothing is decided, the fingerprint is on screen, nothing is pinned.
          expect(await result(), isNull);
          expect(find.textContaining(_fingerprintA), findsWidgets);
          expect(await env.store.certPins(env.hostId, 'web'), isNull);

          await tester.tap(find.byKey(_accept));

          expect(await result(), isTrue);
          expect(await env.store.certPins(env.hostId, 'web'), _fingerprintA);
        },
      );

      testWidgets(
        'refusing a certificate with no pin cancels the page and pins nothing',
        (tester) async {
          final env = await pumpWeb(tester);

          final result = present(tester, env.handlers, _certA);
          await result();
          await tester.tap(find.byKey(_reject));

          expect(await result(), isFalse);
          expect(await env.store.certPins(env.hostId, 'web'), isNull);
          expect(
            await env.trust.decide(env.hostId, 'web', _certA, false),
            isA<TrustAskFirstUse>(),
          );
        },
      );

      testWidgets(
        'dismissing the dialog with system Back pins nothing and loads nothing, like Reject',
        (tester) async {
          final env = await pumpWeb(tester);

          final result = present(tester, env.handlers, _certA);
          expect(await result(), isNull);

          // System Back closes the dialog without a button: a dismissal, which is not an answer.
          await tester.binding.handlePopRoute();

          expect(await result(), isFalse);
          expect(find.byKey(_accept), findsNothing);
          expect(await env.store.certPins(env.hostId, 'web'), isNull);
          expect(env.recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
          expect(
            await env.trust.decide(env.hostId, 'web', _certA, false),
            isA<TrustAskFirstUse>(),
          );
        },
      );

      testWidgets(
        'dismissing the changed-certificate warning with system Back keeps the old pin and loads nothing, like Reject',
        (tester) async {
          final env = await pumpWeb(tester);
          await env.trust.pin(env.hostId, 'web', _certA);

          final result = present(tester, env.handlers, _certB);
          expect(await result(), isNull);
          expect(find.textContaining(_fingerprintB), findsWidgets);

          // System Back closes the warning without a button: a dismissal, which is not a re-trust.
          await tester.binding.handlePopRoute();

          expect(await result(), isFalse);
          expect(find.byKey(_accept), findsNothing);
          // The old pin is still there: a dismissed warning never replaces it.
          expect(await env.store.certPins(env.hostId, 'web'), _fingerprintA);
          expect(env.recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
          expect(
            await env.trust.decide(env.hostId, 'web', _certB, false),
            isA<TrustWarnChanged>(),
          );
        },
      );

      testWidgets(
        'a changed certificate warns with both fingerprints and keeps the old pin on refusal',
        (tester) async {
          final env = await pumpWeb(tester);
          await env.trust.pin(env.hostId, 'web', _certA);

          final result = present(tester, env.handlers, _certB);

          expect(await result(), isNull);
          expect(find.textContaining(_fingerprintA), findsWidgets);
          expect(find.textContaining(_fingerprintB), findsWidgets);

          await tester.tap(find.byKey(_reject));

          expect(await result(), isFalse);
          // The old pin is still there: a changed certificate is never accepted silently.
          expect(await env.store.certPins(env.hostId, 'web'), _fingerprintA);
          expect(
            await env.trust.decide(env.hostId, 'web', _certB, false),
            isA<TrustWarnChanged>(),
          );
        },
      );

      testWidgets('trusting a changed certificate pins the new one', (
        tester,
      ) async {
        final env = await pumpWeb(tester);
        await env.trust.pin(env.hostId, 'web', _certA);

        final result = present(tester, env.handlers, _certB);
        await result();
        await tester.tap(find.byKey(_accept));

        expect(await result(), isTrue);
        expect(await env.store.certPins(env.hostId, 'web'), _fingerprintB);
      });

      testWidgets(
        'a certificate that matches the pin is allowed without asking',
        (tester) async {
          final env = await pumpWeb(tester);
          await env.trust.pin(env.hostId, 'web', _certA);

          final result = present(tester, env.handlers, _certA);

          expect(await result(), isTrue);
          expect(find.byKey(_accept), findsNothing);
          expect(find.textContaining(_fingerprintA), findsNothing);
        },
      );

      testWidgets(
        'a platform-trusted certificate is allowed without asking or pinning',
        (tester) async {
          final env = await pumpWeb(tester);

          final result = present(
            tester,
            env.handlers,
            _certB,
            platformTrusted: true,
          );

          expect(await result(), isTrue);
          expect(find.byKey(_accept), findsNothing);
          expect(await env.store.certPins(env.hostId, 'web'), isNull);
        },
      );

      testWidgets(
        'a second certificate while the dialog is open is refused without a second dialog',
        (tester) async {
          final env = await pumpWeb(tester);

          final first = present(tester, env.handlers, _certA);
          expect(await first(), isNull);

          final second = present(tester, env.handlers, _certB);
          expect(await second(), isFalse);
          expect(find.textContaining(_fingerprintB), findsNothing);
          expect(find.byKey(_accept), findsOneWidget);

          await tester.tap(find.byKey(_accept));

          expect(await first(), isTrue);
          expect(await env.store.certPins(env.hostId, 'web'), _fingerprintA);
        },
      );

      testWidgets(
        'Try opening does not fall back to http:// after the user refuses the certificate',
        (tester) async {
          final store = HostStore(_MemoryBackend());
          final host = await store.addHost(
            name: 'NAS',
            key: _keyA,
            appKey: _appKey,
          );
          final recorder = _Recorder();
          await _pumpScreen(
            tester,
            service: _web,
            mode: BrowserMode.separate,
            recorder: recorder,
            profiles: _FakeProfiles(),
            hostId: host.id,
            trust: CertTrust(store),
            tryOpening: true,
          );
          final handlers = recorder.views.single.handlers;

          final result = present(tester, handlers, _certA);
          expect(await result(), isNull);
          await tester.tap(find.byKey(_reject));
          expect(await result(), isFalse);

          // The platform reports the refused certificate as a TLS failure. The screen must not answer with http://.
          handlers.onTlsFailure(Uri.parse('https://127.0.0.1:8443/'));
          await _settle(tester);

          expect(recorder.loads, [Uri.parse('https://127.0.0.1:8443/')]);
        },
      );

      // A Try opening screen for the https service 'web' on a host in the store, or on a host the store
      // does not have (a pin cannot be written for it). [backend] lets a test make the store fail.
      Future<
        ({
          HostStore store,
          String hostId,
          WebViewHandlers handlers,
          _Recorder recorder,
        })
      >
      pumpTrying(
        WidgetTester tester, {
        required _FlakyBackend backend,
        bool hostInStore = true,
      }) async {
        final store = HostStore(backend);
        final hostId = hostInStore
            ? (await store.addHost(name: 'NAS', key: _keyA, appKey: _appKey)).id
            : 'no-such-host';
        final recorder = _Recorder();
        await _pumpScreen(
          tester,
          service: _web,
          mode: BrowserMode.separate,
          recorder: recorder,
          profiles: _FakeProfiles(),
          hostId: hostId,
          trust: CertTrust(store),
          tryOpening: true,
        );
        return (
          store: store,
          hostId: hostId,
          handlers: recorder.views.single.handlers,
          recorder: recorder,
        );
      }

      final httpsAddress = Uri.parse('https://127.0.0.1:8443/');

      testWidgets(
        'a certificate refused because a dialog is already open is not answered with http://',
        (tester) async {
          final env = await pumpTrying(tester, backend: _FlakyBackend());

          final first = present(tester, env.handlers, _certA);
          expect(await first(), isNull);
          final second = present(tester, env.handlers, _certB);
          expect(await second(), isFalse);

          env.handlers.onTlsFailure(httpsAddress);
          await _settle(tester);

          expect(env.recorder.loads, [httpsAddress]);
        },
      );

      testWidgets(
        'dismissing the dialog with system Back is not answered with http://',
        (tester) async {
          final env = await pumpTrying(tester, backend: _FlakyBackend());

          final result = present(tester, env.handlers, _certA);
          expect(await result(), isNull);
          await tester.binding.handlePopRoute();
          expect(await result(), isFalse);

          env.handlers.onTlsFailure(httpsAddress);
          await _settle(tester);

          expect(env.recorder.loads, [httpsAddress]);
        },
      );

      testWidgets(
        'a tap outside the dialog refuses and pins nothing, and so does a tap outside the changed-certificate warning',
        (tester) async {
          final env = await pumpTrying(tester, backend: _FlakyBackend());

          final first = present(tester, env.handlers, _certA);
          expect(await first(), isNull);
          await tester.tapAt(const Offset(2, 2));
          expect(await first(), isFalse);
          expect(find.byKey(_accept), findsNothing);
          expect(await env.store.certPins(env.hostId, 'web'), isNull);

          await env.store.savePin(env.hostId, 'web', _fingerprintA);
          final changed = present(tester, env.handlers, _certB);
          expect(await changed(), isNull);
          await tester.tapAt(const Offset(2, 2));
          expect(await changed(), isFalse);
          expect(find.byKey(_accept), findsNothing);
          expect(await env.store.certPins(env.hostId, 'web'), _fingerprintA);
        },
      );

      testWidgets(
        'a certificate whose pin cannot be read is refused without a dialog and not answered with http://',
        (tester) async {
          final backend = _FlakyBackend();
          final env = await pumpTrying(tester, backend: backend);
          backend.failReads = true;

          final result = present(tester, env.handlers, _certA);

          expect(await result(), isFalse);
          expect(find.byKey(_accept), findsNothing);
          env.handlers.onTlsFailure(httpsAddress);
          await _settle(tester);
          expect(env.recorder.loads, [httpsAddress]);
        },
      );

      testWidgets(
        'Trust on a host whose pin cannot be written is refused and not answered with http://',
        (tester) async {
          final env = await pumpTrying(
            tester,
            backend: _FlakyBackend(),
            hostInStore: false,
          );

          final result = present(tester, env.handlers, _certA);
          expect(await result(), isNull);
          await tester.tap(find.byKey(_accept));

          expect(await result(), isFalse);
          env.handlers.onTlsFailure(httpsAddress);
          await _settle(tester);
          expect(env.recorder.loads, [httpsAddress]);
        },
      );

      testWidgets('a certificate after a closed dialog asks again', (
        tester,
      ) async {
        final env = await pumpTrying(tester, backend: _FlakyBackend());

        final first = present(tester, env.handlers, _certA);
        expect(await first(), isNull);
        await tester.tap(find.byKey(_reject));
        expect(await first(), isFalse);

        final second = present(tester, env.handlers, _certA);
        expect(await second(), isNull);
        expect(find.byKey(_accept), findsOneWidget);
        await tester.tap(find.byKey(_accept));
        expect(await second(), isTrue);
      });
    });
  });

  group('cursor mode on a TV', () {
    final overlay = find.byType(CursorOverlay);
    const page = ValueKey('fake-webview');

    Future<_CursorWebView> pumpCursor(WidgetTester tester, {required BrowserMode mode, required bool isTv}) async {
      final view = _CursorWebView();
      await _pumpScreen(
        tester,
        service: _web,
        mode: mode,
        recorder: _Recorder(),
        profiles: _FakeProfiles(),
        isTv: isTv,
        createWebView: (profile, handlers) => view,
      );
      return view;
    }

    testWidgets('W1: separate mode on a TV puts the page inside the cursor overlay', (tester) async {
      await pumpCursor(tester, mode: BrowserMode.separate, isTv: true);

      expect(overlay, findsOneWidget);
      expect(find.descendant(of: overlay, matching: find.byKey(page)), findsOneWidget);
    });

    testWidgets('W2: Select taps the page at the centre of the overlay', (tester) async {
      final view = await pumpCursor(tester, mode: BrowserMode.separate, isTv: true);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pump();

      final centre = tester.getSize(overlay).center(Offset.zero);
      expect(view.taps, hasLength(1));
      expect((view.taps.single - centre).distance, lessThan(0.5));
      expect(view.scrolls, isEmpty);
    });

    testWidgets('W3: off a TV there is no overlay', (tester) async {
      await pumpCursor(tester, mode: BrowserMode.separate, isTv: false);

      expect(overlay, findsNothing);
      expect(find.byKey(page), findsOneWidget);
    });

    testWidgets('W4: a view that is not a cursor controller gets no overlay', (tester) async {
      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.separate,
        recorder: _Recorder(),
        profiles: _FakeProfiles(),
        isTv: true,
      );

      expect(overlay, findsNothing);
      expect(find.byKey(page), findsOneWidget);
    });

    testWidgets('W5: in shared mode the login warning stays outside the overlay', (tester) async {
      await pumpCursor(tester, mode: BrowserMode.shared, isTv: true);

      expect(overlay, findsOneWidget);
      final warning = find.textContaining('logins can collide');
      expect(warning, findsOneWidget);
      expect(find.descendant(of: overlay, matching: warning), findsNothing);
    });

    testWidgets('W6: system mode on a TV creates no view and no overlay', (tester) async {
      final recorder = _Recorder();
      await _pumpScreen(
        tester,
        service: _web,
        mode: BrowserMode.system,
        recorder: recorder,
        profiles: _FakeProfiles(),
        isTv: true,
      );

      expect(overlay, findsNothing);
      expect(recorder.views, isEmpty);
    });

    testWidgets('W7: Back leaves the browser', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Text('home')));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => BrowserScreen(
              hostId: _hostId,
              service: _web,
              mode: BrowserMode.separate,
              tryOpening: false,
              originContext: _origins,
              vpnName: null,
              profiles: _FakeProfiles(),
              trust: CertTrust(HostStore(_MemoryBackend())),
              createWebView: (profile, handlers) => _CursorWebView(),
              launchExternal: (url) async => true,
              isTv: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(overlay, findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(find.byType(BrowserScreen), findsNothing);
      expect(find.text('home'), findsOneWidget);
    });
  });
}
