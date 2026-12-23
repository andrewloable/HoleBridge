// The WebView adapter's TLS failure classification (D40): which failed loads the browser screen may retry over
// http:// (WebViewHandlers.onTlsFailure).
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

/// The NavigationDelegate.onWebResourceError for a page whose TLS failures go to [onTlsFailure].
///
/// Only a main-frame load whose TLS handshake failed (see [isTlsHandshakeFailure]) is reported, and only when
/// [certificateReportedFor] does not say the plugin reported a certificate problem about the url's host: a
/// refused or unjudged certificate must never fall back to clear text. The returned callback never throws and
/// never logs.
WebResourceErrorCallback loadErrorHandler({
  required void Function(Uri url) onTlsFailure,
  required TargetPlatform platform,
  bool Function(String host)? certificateReportedFor,
  String? Function(WebResourceError error) errorDomain = webKitErrorDomain,
}) => (error) {
  try {
    if (!isTlsHandshakeFailure(error, platform: platform, errorDomain: errorDomain)) return;
    final url = Uri.parse(error.url!);
    if (certificateReportedFor?.call(url.host) ?? false) return;
    onTlsFailure(url);
  } catch (_) {
    // Fail closed: no fallback, nothing logged.
  }
};

/// True when [error] says the TLS handshake of a main-frame load failed: on Android errorType failedSslHandshake;
/// on iOS and macOS errorCode -1200 in NSURLErrorDomain; never on other platforms.
bool isTlsHandshakeFailure(
  WebResourceError error, {
  required TargetPlatform platform,
  String? Function(WebResourceError error) errorDomain = webKitErrorDomain,
}) {
  if (error.isForMainFrame != true) return false;
  final host = Uri.tryParse(error.url ?? '')?.host ?? '';
  if (host.isEmpty) return false;
  return switch (platform) {
    TargetPlatform.android => error.errorType == WebResourceErrorType.failedSslHandshake,
    TargetPlatform.iOS || TargetPlatform.macOS => error.errorCode == -1200 && errorDomain(error) == 'NSURLErrorDomain',
    _ => false,
  };
}

/// [WebKitWebResourceError.domain], or null for any other class.
String? webKitErrorDomain(WebResourceError error) => error is WebKitWebResourceError ? error.domain : null;
