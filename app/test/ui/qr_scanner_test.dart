import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/ui/qr_scanner.dart';
import 'package:material_ui/material_ui.dart';

/// Shows the scanner on a fake platform view. Returns a function that sends its events, and the calls the
/// scanner made on its channel.
Future<(Future<void> Function(String event, [String? text]), List<String>)> _show(
  WidgetTester tester,
  void Function(String) onCode,
) async {
  final messenger = tester.binding.defaultBinaryMessenger;
  MethodChannel? view;
  final calls = <String>[];
  messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
    if (call.method != 'create') return null;
    final args = call.arguments as Map;
    expect(args['viewType'], 'holebridge/qr_scanner');
    view = MethodChannel('holebridge/qr_scanner_${args['id']}');
    messenger.setMockMethodCallHandler(view!, (call) async => calls.add(call.method));
    return 1;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform_views, null));
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: QrScannerView(onCode: onCode))));
  await tester.pumpAndSettle();
  Future<void> send(String event, [String? text]) async {
    final message = view!.codec.encodeMethodCall(MethodCall(event, text));
    await messenger.handlePlatformMessage(view!.name, message, (_) {});
    await tester.pump();
  }

  return (send, calls);
}

void main() {
  testWidgets('starts the camera view and hands over each code', (tester) async {
    final codes = <String>[];
    final (send, calls) = await _show(tester, codes.add);
    expect(calls, ['start']);

    await send('code', 'first');
    await send('code', 'second');

    expect(codes, ['first', 'second']);
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    expect(find.byType(ios ? UiKitView : AndroidView), findsOneWidget);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  for (final (event, text) in [('denied', 'may not use the camera'), ('failed', 'could not be opened')]) {
    testWidgets('$event shows why there is no picture, and the other way to add a host', (tester) async {
      final (send, _) = await _show(tester, (_) => fail('no code was read'));

      await send(event);

      expect(find.textContaining(text), findsOneWidget);
      expect(find.textContaining('Paste link'), findsOneWidget);
      expect(find.byType(AndroidView), findsNothing, reason: 'the camera view is gone');
    });
  }
}
