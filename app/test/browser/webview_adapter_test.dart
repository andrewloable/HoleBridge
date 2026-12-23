// Tests of the WebView adapter (HoleBridge-hb5.8.33): PluginWebView over a recording webview_flutter platform.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/browser_screen.dart';
import 'package:holebridge/src/browser/webview_adapter.dart';
import 'package:holebridge/src/browser/webview_shim.dart';
import 'package:holebridge/src/tv/cursor_overlay.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../helpers/fake_ssl_error.dart';
import '../helpers/fake_webview_platform.dart';

final _url = Uri.parse('https://127.0.0.1:8443/');

/// The native shim, recording into the test's log.
class FakeShim implements WebViewShim {
  FakeShim(this.log);

  final List<String> log;
  Object? setProfileError;
  Object? tapError;

  @override
  Future<bool> isWebViewAvailable() async => true;

  @override
  Future<bool> isMultiProfileSupported() async => true;

  @override
  Future<void> setProfile(int webViewId, String profileName) async {
    log.add('shim.setProfile:$webViewId:$profileName');
    if (setProfileError case final error?) throw error;
  }

  @override
  Future<bool> deleteProfile(String profileName) async => true;

  @override
  Future<void> tap(int webViewId, double x, double y) async {
    log.add('shim.tap:$webViewId:$x,$y');
    if (tapError case final error?) throw error;
  }

  @override
  Future<void> wheel(int webViewId, double x, double y, double dy) async {
    log.add('shim.wheel:$webViewId:$x,$y:$dy');
    final error = tapError;
    if (error != null) throw error;
  }
}

/// The screen's handlers, recording their calls. onCertificate answers through [certificateAnswer] when set,
/// else with [trustCertificate].
class Handlers {
  final List<String> navigations = [];
  final List<(Uint8List, bool)> certificates = [];
  final List<Uri> tlsFailures = [];
  bool allowNavigation = true;
  bool trustCertificate = true;
  Completer<bool>? certificateAnswer;

  late final handlers = WebViewHandlers(
    onNavigation: (url) {
      navigations.add(url);
      return allowNavigation;
    },
    onCertificate: (der, platformTrusted) {
      certificates.add((der, platformTrusted));
      return certificateAnswer?.future ?? Future.value(trustCertificate);
    },
    onTlsFailure: tlsFailures.add,
  );
}

late List<String> log;
late FakeShim shim;
late WebViewController controller;
late Handlers handlers;

FakePlatformWebViewController get _platform => controller.platform as FakePlatformWebViewController;
FakePlatformNavigationDelegate get _delegate => _platform.delegate!;

PluginWebView _view({
  Object? profile,
  TargetPlatform platform = TargetPlatform.android,
  double ratio = 2.5,
}) => PluginWebView(
  controller: controller,
  handlers: handlers.handlers,
  profile: profile,
  platform: platform,
  shim: shim,
  webViewId: () => 42,
  devicePixelRatio: () => ratio,
  sslErrorHost: (error) => (error as FakeSslError).host,
);

/// The y values of the scrollBy entries in the log; every x must be 0.
List<int> _scrolledY() => [
  for (final entry in log.where((e) => e.startsWith('scrollBy:')))
    () {
      final [x, y] = entry.substring('scrollBy:'.length).split(',').map(int.parse).toList();
      expect(x, 0, reason: entry);
      return y;
    }(),
];

/// Captures print and debugPrint while [body] runs.
Future<List<String>> _printedBy(Future<void> Function() body) async {
  final printed = <String>[];
  final previous = debugPrint;
  debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
  try {
    await runZoned(body, zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => printed.add(line)));
  } finally {
    debugPrint = previous;
  }
  return printed;
}

const _tlsError = WebResourceError(
  errorCode: -11,
  description: 'x',
  errorType: WebResourceErrorType.failedSslHandshake,
  isForMainFrame: true,
  url: 'https://127.0.0.1:8443/',
);

void main() {
  setUp(() {
    log = [];
    WebViewPlatform.instance = FakeWebViewPlatform(log);
    shim = FakeShim(log);
    controller = WebViewController.fromPlatformCreationParams(const PlatformWebViewControllerCreationParams());
    handlers = Handlers();
  });

  group('loading', () {
    test('L1: a shared-mode load sets JavaScript and the delegate, then loads, without the shim', () async {
      await _view().load(_url);

      expect(log, ['setJavaScriptMode:unrestricted', 'setNavigationDelegate', 'loadRequest:https://127.0.0.1:8443/']);
    });

    test('L2: a separate-mode load puts the WebView in its profile first', () async {
      await _view(profile: 'hb-abc').load(_url);

      expect(log, [
        'shim.setProfile:42:hb-abc',
        'setJavaScriptMode:unrestricted',
        'setNavigationDelegate',
        'loadRequest:https://127.0.0.1:8443/',
      ]);
    });

    test('L3: a profile that cannot be applied fails the load and nothing is loaded', () async {
      final refused = PlatformException(code: 'profile');
      shim.setProfileError = refused;

      await expectLater(_view(profile: 'hb-abc').load(_url), throwsA(same(refused)));
      expect(log, ['shim.setProfile:42:hb-abc']);
    });

    test('L4: a profile on iOS or macOS fails the load with a StateError and touches nothing', () async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        log.clear();
        await expectLater(_view(profile: 'hb-abc', platform: platform).load(_url), throwsStateError);
        expect(log, isEmpty, reason: '$platform');
      }
    });

    test('L5: a second load only loads', () async {
      final view = _view(profile: 'hb-abc');
      await view.load(_url);
      log.clear();

      await view.load(Uri.parse('https://127.0.0.1:8443/other'));

      expect(log, ['loadRequest:https://127.0.0.1:8443/other']);
    });

    test('L6: two loads started together set up once and load in call order', () async {
      final view = _view(profile: 'hb-abc');

      await Future.wait([view.load(_url), view.load(Uri.parse('https://127.0.0.1:8443/b'))]);

      expect(log.where((e) => e.startsWith('shim.setProfile')), hasLength(1));
      expect(log.where((e) => e.startsWith('setJavaScriptMode')), hasLength(1));
      expect(log.where((e) => e == 'setNavigationDelegate'), hasLength(1));
      expect(log.where((e) => e.startsWith('loadRequest:')), [
        'loadRequest:https://127.0.0.1:8443/',
        'loadRequest:https://127.0.0.1:8443/b',
      ]);
    });

    test('L7: a load after dispose does nothing', () async {
      final view = _view()..dispose();

      await expectLater(view.load(_url), completes);
      expect(log, isEmpty);
    });

    testWidgets('B1: build shows the plugin widget for the given controller', (tester) async {
      final view = _view();
      expect(view, isA<BrowserWebView>());
      expect(view, isA<CursorController>());

      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: view.build))));

      final widget = tester.widget<WebViewWidget>(find.byType(WebViewWidget));
      expect(widget.platform.params.controller, same(controller.platform));
      expect(find.byKey(const ValueKey('fake-platform-webview')), findsOneWidget);
    });
  });

  group('wiring', () {
    test('V1: main-frame navigation requests are decided by onNavigation; subframes always go on', () async {
      await _view().load(_url);
      final onNavigation = _delegate.onNavigationRequest!;

      handlers.allowNavigation = true;
      expect(
        await onNavigation(const NavigationRequest(url: 'https://example.test/', isMainFrame: true)),
        NavigationDecision.navigate,
      );
      handlers.allowNavigation = false;
      expect(
        await onNavigation(const NavigationRequest(url: 'https://example.test/', isMainFrame: true)),
        NavigationDecision.prevent,
      );
      expect(handlers.navigations, ['https://example.test/', 'https://example.test/']);

      expect(
        await onNavigation(const NavigationRequest(url: 'https://frame.test/', isMainFrame: false)),
        NavigationDecision.navigate,
      );
      expect(handlers.navigations, hasLength(2), reason: 'a subframe does not ask');
    });

    test('V2: SSL errors about the own host reach onCertificate; others are cancelled', () async {
      await _view().load(_url);
      final trusted = FakeSslError(der: Uint8List.fromList([1, 2, 3]));
      _delegate.onSslAuthError!(trusted);
      await pumpEventQueue();
      expect(handlers.certificates.single.$1, [1, 2, 3]);
      expect(handlers.certificates.single.$2, isFalse);
      expect(trusted.calls, ['proceed']);

      final other = FakeSslError(der: Uint8List.fromList([1, 2, 3]), host: 'other.example');
      _delegate.onSslAuthError!(other);
      await pumpEventQueue();
      expect(other.calls, ['cancel']);
      expect(handlers.certificates, hasLength(1));
    });

    test('V2: the own host is the host of the first load', () async {
      await _view().load(Uri.parse('https://web.living-room.internal/'));
      final error = FakeSslError(der: Uint8List.fromList([1, 2, 3]), host: 'web.living-room.internal');
      _delegate.onSslAuthError!(error);
      await pumpEventQueue();

      expect(error.calls, ['proceed']);
    });

    test('V3: a TLS handshake failure reaches onTlsFailure, unless a certificate problem was reported first', () async {
      await _view().load(_url);
      _delegate.onWebResourceError!(_tlsError);
      expect(handlers.tlsFailures, [_url]);

      _delegate.onSslAuthError!(FakeSslError(noCertificate: true));
      await pumpEventQueue();
      _delegate.onWebResourceError!(_tlsError);
      expect(handlers.tlsFailures, hasLength(1), reason: 'no clear-text fallback after a certificate problem');
    });

    test('V4: dispose cancels a pending SSL error and a later answer does not proceed', () async {
      final view = _view();
      await view.load(_url);
      handlers.certificateAnswer = Completer<bool>();
      final error = FakeSslError(der: Uint8List.fromList([1, 2, 3]));
      _delegate.onSslAuthError!(error);
      await pumpEventQueue();

      view.dispose();
      await pumpEventQueue();
      expect(error.calls, ['cancel']);

      handlers.certificateAnswer!.complete(true);
      await pumpEventQueue();
      expect(error.calls, ['cancel']);
    });
  });

  group('scrolling', () {
    const at = Offset(3, 4);
    PluginWebView mac() => _view(platform: TargetPlatform.macOS, ratio: 2.625);

    test('S1: Android sends a wheel event at the pointer, in physical pixels', () async {
      await _view(ratio: 2.0).scroll(10, at);
      await _view(ratio: 2.5).scroll(-0.4, at);

      expect(log, ['shim.wheel:42:6.0,8.0:20.0', 'shim.wheel:42:7.5,10.0:-1.0']);
    });

    test('S2: elsewhere the fractional part is carried from call to call', () async {
      final view = mac();
      for (var i = 0; i < 4; i++) {
        await view.scroll(10.25, at);
      }

      expect(_scrolledY().fold(0, (a, b) => a + b), 41);
    });

    test('S3: the same upwards', () async {
      final view = mac();
      for (var i = 0; i < 4; i++) {
        await view.scroll(-10.25, at);
      }

      expect(_scrolledY().fold(0, (a, b) => a + b), -41);
    });

    test('S4: less than a point scrolls nothing until it adds up', () async {
      final view = mac();
      await view.scroll(0.4, at);
      await view.scroll(0.4, at);
      expect(log, isEmpty);

      await view.scroll(0.4, at);
      expect(log, ['scrollBy:0,1']);
    });

    test('S5: iOS and macOS scroll in points', () async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        log.clear();
        await _view(platform: platform, ratio: 3.0).scroll(10, at);
        expect(log, ['scrollBy:0,10'], reason: '$platform');
      }
    });

    test('S6: a ratio of 0 or NaN counts as 1.0', () async {
      for (final ratio in [0.0, double.nan]) {
        log.clear();
        await _view(ratio: ratio).scroll(10, at);
        expect(log, ['shim.wheel:42:3.0,4.0:10.0'], reason: 'ratio $ratio');
      }
    });

    test('S7: scrolls started together still carry the fraction', () async {
      final view = mac();

      await Future.wait([for (var i = 0; i < 6; i++) view.scroll(10.25, at)]);

      expect(_scrolledY().fold(0, (a, b) => a + b), 61);
    });

    test('S8: a failing scroll does not escape', () async {
      _platform.scrollError = PlatformException(code: 'scroll');
      shim.tapError = PlatformException(code: 'wheel');

      await expectLater(mac().scroll(10, at), completes);
      await expectLater(_view().scroll(10, at), completes);
    });

    test('S9: after dispose, scroll and tap do nothing', () async {
      final view = _view()..dispose();

      await expectLater(view.scroll(10, at), completes);
      await expectLater(view.tap(const Offset(10, 20)), completes);
      expect(log, isEmpty);
    });
  });

  group('tapping', () {
    test('T1: Android taps through the shim in physical pixels', () async {
      await _view(ratio: 2.5).tap(const Offset(10, 20));

      expect(log, ['shim.tap:42:25.0,50.0']);
    });

    test('T2: iOS and macOS do not tap', () async {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        await expectLater(_view(platform: platform).tap(const Offset(10, 20)), completes);
      }
      expect(log, isEmpty);
    });

    test('T3: a failing shim tap does not escape', () async {
      shim.tapError = PlatformException(code: 'tap');

      await expectLater(_view().tap(const Offset(10, 20)), completes);
    });
  });

  test('T11 (HoleBridge-5vk.55): webViewFor has no in-app browser on Windows or Linux', () {
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        expect(
          () => webViewFor(null, handlers.handlers),
          throwsA(isA<UnsupportedError>()),
          reason: '$platform',
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
    expect(log, isEmpty);
  });

  test('N1: the adapter prints nothing', () async {
    final printed = await _printedBy(() async {
      // L2
      final view = _view(profile: 'hb-abc');
      await view.load(_url);
      // V2
      _delegate.onSslAuthError!(FakeSslError(der: Uint8List.fromList([1, 2, 3])));
      await pumpEventQueue();
      // V3
      _delegate.onWebResourceError!(_tlsError);
      // S2
      for (var i = 0; i < 4; i++) {
        await _view(ratio: 2.625).scroll(10, Offset.zero);
      }
      // T1
      await view.tap(const Offset(10, 20));
    });

    expect(printed, isEmpty);
  });
}
