// The tray_manager adapter (TrayManagerIcon) against a mocked tray_manager channel. The shell's tests fake
// TrayIcon, so these are the only tests of what the adapter sends the plugin and of what a pick sends back.
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/desktop/tray.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tray_manager');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('show sets the app icon, then the menu that was set before the icon was shown', () async {
    final icon = TrayManagerIcon();
    await icon.setMenu(const [TrayMenuItem(id: 'open', label: 'Open HoleBridge')]);
    expect(
      calls,
      isEmpty,
      reason: 'a menu set before the icon is shown waits for it (Linux needs the icon first)',
    );

    await icon.show();

    expect(calls.map((call) => call.method).toList(), ['setIcon', 'setContextMenu']);
    final iconPath = calls.first.arguments['iconPath'] as String;
    expect(
      iconPath,
      contains(Platform.isWindows ? 'app_icon.ico' : 'app_icon.png'),
      reason: 'Windows takes the ICO, macOS and Linux the PNG',
    );
    final items = (calls.last.arguments['menu'] as Map)['items'] as List;
    expect(
      [for (final item in items) (item as Map)['key']],
      ['open'],
      reason: 'each menu item carries its TrayMenuItem id as its key',
    );
    expect((items.single as Map)['label'], 'Open HoleBridge');
  });

  test('a menu pick emits the id of its TrayMenuItem', () async {
    final icon = TrayManagerIcon();
    await icon.setMenu(const [TrayMenuItem(id: 'quit', label: 'Quit')]);
    await icon.show();
    final items = (calls.last.arguments['menu'] as Map)['items'] as List;
    final nativeId = (items.single as Map)['id'] as int;

    final picks = <String>[];
    final subscription = icon.selections.listen(picks.add);

    // The native side reports a pick by the menu item's id, on the tray channel.
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onTrayMenuItemClick', {'id': nativeId}),
      ),
      null,
    );
    await Future<void>.delayed(Duration.zero);

    expect(picks, ['quit'], reason: 'the shell maps the id back to its action');
    await subscription.cancel();
  });
}
