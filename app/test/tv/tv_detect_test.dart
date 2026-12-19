// detectTv (lib/src/tv/tv_detect.dart) asks Android whether the app runs on a TV, through the
// "holebridge/device" method channel. Any other platform answers false without asking the channel.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/tv/tv_detect.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(deviceChannelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Registers [handler] on the device channel for this test, and removes it afterwards.
  void mockChannel(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  test('on Android the channel answers true, so detectTv is true', () async {
    final methods = <String>[];
    mockChannel((call) async {
      methods.add(call.method);
      return true;
    });

    expect(await detectTv(platform: TargetPlatform.android), isTrue);
    expect(methods, ['isTv'], reason: 'the channel is asked once, for isTv');
  });

  test('on Android the channel answers false, so detectTv is false', () async {
    mockChannel((call) async => false);

    expect(await detectTv(platform: TargetPlatform.android), isFalse);
  });

  test('on Android a platform error from the channel is false', () async {
    mockChannel((call) async => throw PlatformException(code: 'x'));

    expect(await detectTv(platform: TargetPlatform.android), isFalse);
  });

  test('on Android with no handler on the channel (MissingPluginException) is false', () async {
    // No handler is registered, so the channel reports a missing plugin.
    expect(await detectTv(platform: TargetPlatform.android), isFalse);
  });

  test('on Android a null answer from the channel is false', () async {
    mockChannel((call) async => null);

    expect(await detectTv(platform: TargetPlatform.android), isFalse);
  });

  test('on iOS detectTv is false and the channel is never asked', () async {
    final methods = <String>[];
    mockChannel((call) async {
      methods.add(call.method);
      return true;
    });

    expect(await detectTv(platform: TargetPlatform.iOS), isFalse);
    expect(methods, isEmpty, reason: 'only Android has a TV mode to ask about');
  });
}
