// The main-frame navigation callback of the WebView adapter (docs/decisions.md D40): the plugin's
// NavigationDelegate.onNavigationRequest, answered by the browser screen's WebViewHandlers.onNavigation.
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

/// The NavigationDelegate.onNavigationRequest for a page whose events go to [onNavigation].
///
/// A main-frame navigation asks [onNavigation]: true lets it go on, false prevents it (the browser screen has
/// then loaded the mapped local address itself). A subframe (an ad, an embed) goes on natively, unasked, because
/// link mapping is for the page itself. An [onNavigation] that throws prevents the navigation: one the screen
/// could not judge is not followed. The answer is immediate, never a Future, and the handler holds no state.
NavigationRequestCallback navigationRequestHandler(bool Function(String url) onNavigation) => (request) {
  if (!request.isMainFrame) return NavigationDecision.navigate;
  try {
    return onNavigation(request.url) ? NavigationDecision.navigate : NavigationDecision.prevent;
  } catch (_) {
    return NavigationDecision.prevent;
  }
};
