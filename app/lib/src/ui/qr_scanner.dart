// The camera view of Scan QR on Android and iOS (docs/decisions.md D43): the platform view of QrScannerPlugin.kt and
// QrScanner.swift.
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Shows the back camera and calls [onCode] with the text of each QR code it reads, also when it reads the
/// same one again. The first use asks for the camera permission. Without a permission or a camera it shows
/// why, in place of the picture. The text can hold the application key: it is never logged.
class QrScannerView extends StatefulWidget {
  const QrScannerView({super.key, required this.onCode});

  final void Function(String code) onCode;

  @override
  State<QrScannerView> createState() => _QrScannerViewState();
}

class _QrScannerViewState extends State<QrScannerView> {
  MethodChannel? _channel;
  String? _problem;

  void _created(int id) {
    final channel = _channel = MethodChannel('holebridge/qr_scanner_$id');
    channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      switch (call.method) {
        case 'code':
          widget.onCode(call.arguments as String);
        case 'denied':
          setState(
            () => _problem =
                "HoleBridge may not use the camera. Allow it in this device's settings, or use Paste link.",
          );
        case 'failed':
          setState(() => _problem = 'The camera could not be opened. Use Paste link instead.');
      }
    });
    channel.invokeMethod<void>('start');
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final problem = _problem;
    if (problem != null) return Center(child: Text(problem, textAlign: TextAlign.center));
    return defaultTargetPlatform == TargetPlatform.iOS
        ? UiKitView(viewType: 'holebridge/qr_scanner', onPlatformViewCreated: _created)
        : AndroidView(viewType: 'holebridge/qr_scanner', onPlatformViewCreated: _created);
  }
}
