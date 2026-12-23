// The Dart side of the Android WebView shim (D40): what the WebView adapter asks of the native WebView that
// webview_flutter does not offer.

/// The native side of the Android WebView shim (task HoleBridge-hb5.8.37).
abstract interface class WebViewShim {
  /// True when the device has a usable system WebView.
  Future<bool> isWebViewAvailable();

  /// True when the system WebView supports profiles (androidx.webkit MULTI_PROFILE), the per-service storage of
  /// separate mode.
  Future<bool> isMultiProfileSupported();

  /// Puts the native WebView [webViewId] in the profile [profileName], creating it when needed. Must come before
  /// anything else is done with that WebView; throws when the profile cannot be applied.
  Future<void> setProfile(int webViewId, String profileName);

  /// Deletes the profile [profileName] and its storage. False when it was in use or did not exist.
  Future<bool> deleteProfile(String profileName);

  /// Dispatches a tap at ([x], [y]) in physical pixels on the native WebView [webViewId].
  Future<void> tap(int webViewId, double x, double y);

  /// Sends a mouse wheel event at ([x], [y]) on the native WebView [webViewId] that scrolls what is there by [dy],
  /// down when positive, all in physical pixels.
  Future<void> wheel(int webViewId, double x, double y, double dy);
}
