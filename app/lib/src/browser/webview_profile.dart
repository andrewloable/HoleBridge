// The WebView adapter's store profiles and platform probes (D40): the value each platform needs for a store id,
// and the two probe inputs of platformCaps.
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;

import 'platform_adapter.dart';
import 'webview_shim.dart';

/// False until the Darwin data store patch (task HoleBridge-hb5.8.38) lands and flips it; until then iOS and macOS
/// use the shared store.
const bool darwinPerServiceStorage = false;

/// The platform's storage profile for [storeId] (PlatformProfiles.openStore): storeProfileName on Android,
/// storeUuid on iOS and macOS. Any other platform throws UnsupportedError: it is in system mode and never asks
/// for a store. [platform] defaults to defaultTargetPlatform. Never logs.
Future<Object> openStoreProfile(String storeId, {TargetPlatform? platform}) async =>
    switch (platform ?? defaultTargetPlatform) {
      TargetPlatform.android => storeProfileName(storeId),
      TargetPlatform.iOS || TargetPlatform.macOS => storeUuid(storeId),
      _ => throw UnsupportedError('this platform has no per-service WebView store'),
    };

/// What the WebView probe found: the two inputs of platformCaps.
class WebViewProbe {
  const WebViewProbe({required this.webViewAvailable, required this.perServiceStorage});

  /// A usable WebView exists.
  final bool webViewAvailable;

  /// The WebView can keep a store per service.
  final bool perServiceStorage;
}

/// Probes the WebView: on Android through [shim] (an error counts as false); on iOS and macOS a WebView always
/// exists and per-service storage needs [darwinStoreSupported] and iOS 17+ or macOS 14+, read from
/// [operatingSystemVersion] (Platform.operatingSystemVersion; unparseable counts as unsupported); elsewhere
/// nothing. Fails closed. Never logs.
Future<WebViewProbe> probeWebView({
  required TargetPlatform platform,
  required WebViewShim shim,
  String? operatingSystemVersion,
  bool darwinStoreSupported = darwinPerServiceStorage,
}) async {
  switch (platform) {
    case TargetPlatform.android:
      if (!await _answer(shim.isWebViewAvailable)) {
        return const WebViewProbe(webViewAvailable: false, perServiceStorage: false);
      }
      return WebViewProbe(webViewAvailable: true, perServiceStorage: await _answer(shim.isMultiProfileSupported));
    case TargetPlatform.iOS || TargetPlatform.macOS:
      final major = int.tryParse(RegExp(r'\d+').firstMatch(operatingSystemVersion ?? '')?.group(0) ?? '');
      final minimum = platform == TargetPlatform.iOS ? 17 : 14;
      return WebViewProbe(
        webViewAvailable: true,
        perServiceStorage: darwinStoreSupported && major != null && major >= minimum,
      );
    default:
      return const WebViewProbe(webViewAvailable: false, perServiceStorage: false);
  }
}

/// The shim's answer, false when it throws.
Future<bool> _answer(Future<bool> Function() ask) async {
  try {
    return await ask();
  } catch (_) {
    return false;
  }
}
