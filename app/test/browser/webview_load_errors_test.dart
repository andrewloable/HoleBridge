// Tests of the WebView adapter's TLS failure classification (HoleBridge-hb5.8.31): only a main-frame TLS
// handshake failure, by each platform's own rule, reaches onTlsFailure.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/webview_load_errors.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

const _url = 'https://127.0.0.1:8443/';

WebResourceError _android({
  int errorCode = -11,
  WebResourceErrorType? errorType = WebResourceErrorType.failedSslHandshake,
  bool? isForMainFrame = true,
  String? url = _url,
}) => WebResourceError(
  errorCode: errorCode,
  description: 'x',
  errorType: errorType,
  isForMainFrame: isForMainFrame,
  url: url,
);

WebResourceError _apple({int errorCode = -1200, bool? isForMainFrame = true, WebResourceErrorType? errorType}) =>
    WebResourceError(
      errorCode: errorCode,
      description: 'x',
      errorType: errorType,
      isForMainFrame: isForMainFrame,
      url: _url,
    );

String? Function(WebResourceError) _domain(String? domain) => (_) => domain;

/// The urls onTlsFailure was called with when [error] went through a handler for [platform].
List<Uri> _reported(
  WebResourceError error,
  TargetPlatform platform, {
  String? domain = 'NSURLErrorDomain',
  bool Function(String host)? certificateReportedFor,
}) {
  final urls = <Uri>[];
  loadErrorHandler(
    onTlsFailure: urls.add,
    platform: platform,
    certificateReportedFor: certificateReportedFor,
    errorDomain: _domain(domain),
  )(error);
  return urls;
}

void main() {
  test('E1: an Android main-frame SSL handshake failure is reported with its url', () {
    expect(_reported(_android(), TargetPlatform.android), [Uri.parse(_url)]);
  });

  test('E2: an Android subframe failure, or one that does not say, is not reported', () {
    expect(_reported(_android(isForMainFrame: false), TargetPlatform.android), isEmpty);
    expect(_reported(_android(isForMainFrame: null), TargetPlatform.android), isEmpty);
  });

  test('E3: other Android error types, and handshake failures without a usable url, are not reported', () {
    for (final type in [
      WebResourceErrorType.connect,
      WebResourceErrorType.timeout,
      WebResourceErrorType.hostLookup,
      WebResourceErrorType.unknown,
      WebResourceErrorType.io,
    ]) {
      expect(_reported(_android(errorType: type), TargetPlatform.android), isEmpty, reason: '$type');
    }
    for (final url in [null, 'not a url', 'about:blank']) {
      expect(_reported(_android(url: url), TargetPlatform.android), isEmpty, reason: 'url $url');
    }
  });

  test('E4: a host the plugin reported a certificate problem about is never retried in clear text', () {
    final asked = <String>[];
    expect(
      _reported(
        _android(),
        TargetPlatform.android,
        certificateReportedFor: (host) {
          asked.add(host);
          return host == '127.0.0.1';
        },
      ),
      isEmpty,
    );
    expect(asked, ['127.0.0.1'], reason: 'the url host');
    expect(_reported(_android(), TargetPlatform.android, certificateReportedFor: (_) => false), [Uri.parse(_url)]);
    expect(_reported(_android(), TargetPlatform.android), [Uri.parse(_url)]);
  });

  test('E5: an iOS or macOS main-frame -1200 in NSURLErrorDomain is reported with its url', () {
    for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
      expect(_reported(_apple(), platform), [Uri.parse(_url)], reason: '$platform');
    }
  });

  test('E6: cancelled, certificate, timeout, lookup and connect codes are not reported on Apple platforms', () {
    for (final code in [-999, -1201, -1202, -1203, -1204, -1205, -1206, -1001, -1003, -1004]) {
      expect(_reported(_apple(errorCode: code), TargetPlatform.iOS), isEmpty, reason: 'code $code');
    }
  });

  test('E7: -1200 outside NSURLErrorDomain is not reported', () {
    expect(_reported(_apple(), TargetPlatform.iOS, domain: 'WKErrorDomain'), isEmpty);
    expect(_reported(_apple(), TargetPlatform.iOS, domain: null), isEmpty);
  });

  test('E8: a subframe -1200 is not reported, and each platform applies only its own rule', () {
    expect(_reported(_apple(isForMainFrame: false), TargetPlatform.iOS), isEmpty);
    expect(_reported(_android(), TargetPlatform.iOS), isEmpty, reason: 'the Android rule on iOS');
    expect(_reported(_apple(), TargetPlatform.android), isEmpty, reason: 'the Apple rule on Android');
  });

  test('E9: other platforms report nothing', () {
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux, TargetPlatform.fuchsia]) {
      expect(_reported(_android(), platform), isEmpty, reason: '$platform, Android error');
      expect(_reported(_apple(), platform), isEmpty, reason: '$platform, Apple error');
    }
  });

  test('E10: a throwing onTlsFailure does not escape the handler', () {
    final handler = loadErrorHandler(
      onTlsFailure: (_) => throw StateError('screen failed'),
      platform: TargetPlatform.android,
    );
    expect(() => handler(_android()), returnsNormally);
  });

  test('E11: isTlsHandshakeFailure truth table', () {
    bool check(WebResourceError error, TargetPlatform platform, {String? domain = 'NSURLErrorDomain'}) =>
        isTlsHandshakeFailure(error, platform: platform, errorDomain: _domain(domain));

    expect(check(_android(), TargetPlatform.android), isTrue);
    expect(check(_apple(), TargetPlatform.iOS), isTrue);
    expect(check(_android(isForMainFrame: false), TargetPlatform.android), isFalse);
    expect(check(_apple(errorCode: -1202), TargetPlatform.iOS), isFalse);
    expect(check(_apple(errorCode: -999), TargetPlatform.iOS), isFalse);
    expect(check(_apple(), TargetPlatform.iOS, domain: 'WKErrorDomain'), isFalse);
  });

  test('E12: the handler prints nothing', () {
    final printed = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
    try {
      runZoned(
        () {
          _reported(_android(), TargetPlatform.android);
          _reported(_apple(), TargetPlatform.iOS);
          for (final code in [-999, -1201, -1202, -1203, -1204, -1205, -1206, -1001, -1003, -1004]) {
            _reported(_apple(errorCode: code), TargetPlatform.iOS);
          }
        },
        zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => printed.add(line)),
      );
    } finally {
      debugPrint = previous;
    }
    expect(printed, isEmpty);
  });

  test('E13: webKitErrorDomain is null for an error that is not WebKit', () {
    expect(webKitErrorDomain(const WebResourceError(errorCode: 1, description: '')), isNull);
  });
}
