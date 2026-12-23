// The Dart facade of the Android WebView shim (D40): WebViewShim over the "holebridge/webview" method channel of
// WebViewShimPlugin.kt.
import 'package:flutter/services.dart';

import 'webview_shim.dart';

/// The method channel of the Android WebView shim.
const String webViewShimChannelName = 'holebridge/webview';

const _channel = MethodChannel(webViewShimChannelName);

/// [WebViewShim] over [webViewShimChannelName]. The probes and deleteProfile fail closed to false; setProfile,
/// tap and wheel let a platform error through, so the adapter can fail the load. Never logs.
class MethodChannelWebViewShim implements WebViewShim {
  const MethodChannelWebViewShim();

  @override
  Future<bool> isWebViewAvailable() => _bool('isWebViewAvailable');

  @override
  Future<bool> isMultiProfileSupported() => _bool('isMultiProfileSupported');

  @override
  Future<void> setProfile(int webViewId, String profileName) =>
      _channel.invokeMethod<void>('setProfile', {'id': webViewId, 'name': profileName});

  @override
  Future<bool> deleteProfile(String profileName) => _bool('deleteProfile', {'name': profileName});

  @override
  Future<void> tap(int webViewId, double x, double y) =>
      _channel.invokeMethod<void>('tap', {'id': webViewId, 'x': x, 'y': y});

  @override
  Future<void> wheel(int webViewId, double x, double y, double dy) =>
      _channel.invokeMethod<void>('wheel', {'id': webViewId, 'x': x, 'y': y, 'dy': dy});

  /// The channel's bool answer; null or any error is false.
  Future<bool> _bool(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<bool>(method, arguments) ?? false;
    } catch (_) {
      return false;
    }
  }
}
