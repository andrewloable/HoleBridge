import 'dart:typed_data';

import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

/// An SSL error as the plugin reports it, for the WebView adapter tests (HoleBridge-hb5.8.29, HoleBridge-hb5.8.33).
/// [calls] records proceed and cancel in order. With [throwOnProceed], proceed throws a StateError instead.
class FakeSslError extends PlatformSslAuthError {
  FakeSslError({Uint8List? der, bool noCertificate = false, this.throwOnProceed = false, this.host = '127.0.0.1'})
    : super(certificate: noCertificate ? null : X509Certificate(data: der), description: 'fake');

  /// The host the error is about.
  final String host;

  final bool throwOnProceed;

  final List<String> calls = [];

  @override
  Future<void> proceed() async {
    if (throwOnProceed) throw StateError('proceed failed');
    calls.add('proceed');
  }

  @override
  Future<void> cancel() async {
    calls.add('cancel');
  }
}
