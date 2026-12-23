// A recording webview_flutter platform for the WebView adapter's tests (HoleBridge-hb5.8.33). Install it with
// WebViewPlatform.instance = FakeWebViewPlatform(log).
import 'package:flutter/widgets.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

class FakeWebViewPlatform extends WebViewPlatform {
  FakeWebViewPlatform(this.log);

  /// What the controllers did, in order, shared with the test's other fakes.
  final List<String> log;

  @override
  PlatformWebViewController createPlatformWebViewController(PlatformWebViewControllerCreationParams params) =>
      FakePlatformWebViewController(params, log);

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(PlatformNavigationDelegateCreationParams params) =>
      FakePlatformNavigationDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(PlatformWebViewWidgetCreationParams params) =>
      FakePlatformWebViewWidget(params);
}

class FakePlatformWebViewController extends PlatformWebViewController {
  FakePlatformWebViewController(super.params, this.log) : super.implementation();

  final List<String> log;

  /// The delegate given to setPlatformNavigationDelegate, so a test can call its callbacks.
  FakePlatformNavigationDelegate? delegate;

  /// When set, scrollBy throws it after logging.
  Object? scrollError;

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async =>
      log.add('setJavaScriptMode:${javaScriptMode.name}');

  @override
  Future<void> setPlatformNavigationDelegate(PlatformNavigationDelegate handler) async {
    delegate = handler as FakePlatformNavigationDelegate;
    log.add('setNavigationDelegate');
  }

  @override
  Future<void> loadRequest(LoadRequestParams params) async => log.add('loadRequest:${params.uri}');

  @override
  Future<void> scrollBy(int x, int y) async {
    log.add('scrollBy:$x,$y');
    if (scrollError case final error?) throw error;
  }
}

class FakePlatformNavigationDelegate extends PlatformNavigationDelegate {
  FakePlatformNavigationDelegate(super.params) : super.implementation();

  NavigationRequestCallback? onNavigationRequest;
  SslAuthErrorCallback? onSslAuthError;
  WebResourceErrorCallback? onWebResourceError;

  @override
  Future<void> setOnNavigationRequest(NavigationRequestCallback onNavigationRequest) async =>
      this.onNavigationRequest = onNavigationRequest;

  @override
  Future<void> setOnSSlAuthError(SslAuthErrorCallback onSslAuthError) async => this.onSslAuthError = onSslAuthError;

  @override
  Future<void> setOnWebResourceError(WebResourceErrorCallback onWebResourceError) async =>
      this.onWebResourceError = onWebResourceError;
}

class FakePlatformWebViewWidget extends PlatformWebViewWidget {
  FakePlatformWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox(key: ValueKey('fake-platform-webview'));
}
