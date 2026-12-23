// The WebView adapter (D40): BrowserWebView and CursorController over webview_flutter.
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart' show PlatformSslAuthError;
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../tv/cursor_overlay.dart';
import 'browser_screen.dart';
import 'webview_certificate.dart';
import 'webview_load_errors.dart';
import 'webview_navigation.dart';
import 'webview_shim.dart';
import 'webview_shim_channel.dart';

/// One in-app browser page over a webview_flutter [WebViewController].
///
/// - Storage: [profile] null is shared mode, the platform's default store. In separate mode on Android the first
///   load puts the WebView in the profile through [WebViewShim.setProfile] BEFORE anything else (JavaScript
///   mode, navigation delegate, load request): androidx.webkit refuses a profile once the WebView has navigated
///   or run JavaScript. If the profile cannot be applied the load fails; it never falls back to the shared
///   store. A profile on iOS or macOS fails the load with a StateError until per-service storage exists there.
/// - Events: navigation requests go to [WebViewHandlers.onNavigation] (main frame only), SSL errors through an
///   [SslErrorGate] for the host of the first load to [WebViewHandlers.onCertificate], and TLS handshake failures
///   to [WebViewHandlers.onTlsFailure], never for a host the gate has seen a certificate problem about.
/// - Cursor: [scroll] and [tap] take logical pixels. On Android the shim does both in physical pixels, so they are
///   multiplied by [devicePixelRatio] (0 or NaN counts as 1.0); iOS and macOS scroll in points, carry the fractional
///   part of a scroll to the next call, and have no tap. Neither ever throws or
///   completes with an error: the cursor overlay calls them unawaited.
/// - Never logs urls, hosts, profile names, certificate bytes or pointer positions.
class PluginWebView implements BrowserWebView, CursorController {
  PluginWebView({
    required this._controller,
    required this._handlers,
    required this._profile,
    required this._platform,
    required this._shim,
    required this._webViewId,
    required this._devicePixelRatio,
    this._sslErrorHost = platformSslErrorHost,
  });

  final WebViewController _controller;
  final WebViewHandlers _handlers;
  final Object? _profile;
  final TargetPlatform _platform;
  final WebViewShim _shim;
  final int Function() _webViewId;
  final double Function() _devicePixelRatio;
  final String? Function(PlatformSslAuthError error) _sslErrorHost;
  late final SslErrorGate _gate = SslErrorGate(
    onCertificate: _handlers.onCertificate,
    ownHost: () => _ownHost,
    errorHost: _sslErrorHost,
  );

  bool _disposed = false;

  /// The first load's preparation, shared by overlapping first loads. A failure is rethrown to every later load
  /// too: never retried, never a fallback to the shared store.
  Future<void>? _preparing;

  /// The host of the first load: the only host whose certificate problems reach the screen.
  String? _ownHost;

  /// The part of a scroll smaller than a whole point, carried to the next call (not on Android).
  double _carry = 0;

  @override
  Widget build(BuildContext context) => WebViewWidget(controller: _controller);

  /// Loads [url]. The first call puts the WebView in its profile first (separate mode), then sets JavaScript and
  /// the navigation delegate; it fails when the profile cannot be applied.
  @override
  Future<void> load(Uri url) async {
    if (_disposed) return;
    await (_preparing ??= _prepare(url));
    if (_disposed) return;
    await _controller.loadRequest(url);
  }

  Future<void> _prepare(Uri url) async {
    if (_profile != null) {
      if (_platform != TargetPlatform.android) {
        throw StateError('per-service storage is not available on this platform');
      }
      await _shim.setProfile(_webViewId(), _profile as String);
    }
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: navigationRequestHandler(_handlers.onNavigation),
        onSslAuthError: (error) => unawaited(_gate.handle(error.platform)),
        onWebResourceError: loadErrorHandler(
          onTlsFailure: _handlers.onTlsFailure,
          platform: _platform,
          certificateReportedFor: _gate.hasReported,
        ),
      ),
    );
    _ownHost = url.host;
  }

  /// Cancels the pending certificate questions; later calls do nothing. webview_flutter has no dispose of its own.
  @override
  void dispose() {
    _disposed = true;
    _gate.dispose();
  }

  /// Taps at [position] (logical pixels) through the shim on Android; nothing elsewhere. Never throws.
  @override
  Future<void> tap(Offset position) async {
    if (_disposed || _platform != TargetPlatform.android) return;
    try {
      final ratio = _ratio();
      await _shim.tap(_webViewId(), position.dx * ratio, position.dy * ratio);
    } catch (_) {}
  }

  /// Scrolls by [dy] logical pixels: on Android what is at [position], with a mouse wheel event through the shim,
  /// because scrollBy there runs past the ends of the page and moves no inner panel; elsewhere the page, in whole
  /// points with the fraction carried. Never throws.
  @override
  Future<void> scroll(double dy, Offset position) async {
    if (_disposed) return;
    try {
      if (_platform == TargetPlatform.android) {
        final ratio = _ratio();
        return await _shim.wheel(_webViewId(), position.dx * ratio, position.dy * ratio, dy * ratio);
      }
      final total = dy + _carry;
      final whole = total.truncate();
      _carry = total - whole;
      if (whole != 0) await _controller.scrollBy(0, whole);
    } catch (_) {}
  }

  double _ratio() {
    final ratio = _devicePixelRatio();
    return ratio.isFinite && ratio > 0 ? ratio : 1.0;
  }
}

/// The app's [WebViewFactory]: a [PluginWebView] over a new webview_flutter controller for this platform, with
/// the Android shim. Only Android, iOS and macOS have the in-app browser (docs/decisions.md D40); any other
/// platform is in system mode and never gets here, so it throws UnsupportedError.
BrowserWebView webViewFor(Object? profile, WebViewHandlers handlers) {
  final platform = defaultTargetPlatform;
  final PlatformWebViewControllerCreationParams params = switch (platform) {
    TargetPlatform.android => AndroidWebViewControllerCreationParams(),
    TargetPlatform.iOS || TargetPlatform.macOS => WebKitWebViewControllerCreationParams(),
    _ => throw UnsupportedError('this platform has no in-app browser'),
  };
  final controller = WebViewController.fromPlatformCreationParams(params);
  return PluginWebView(
    controller: controller,
    handlers: handlers,
    profile: profile,
    platform: platform,
    shim: const MethodChannelWebViewShim(),
    webViewId: () => (controller.platform as AndroidWebViewController).webViewIdentifier,
    devicePixelRatio: () => WidgetsBinding.instance.platformDispatcher.views.firstOrNull?.devicePixelRatio ?? 1.0,
  );
}
