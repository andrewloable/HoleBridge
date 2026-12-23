// MethodChannelWebViewShim (lib/src/browser/webview_shim_channel.dart) over the "holebridge/webview" channel
// (HoleBridge-hb5.8.37): probes and deleteProfile fail closed to false; setProfile, tap and wheel let errors through.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/webview_shim_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(webViewShimChannelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const shim = MethodChannelWebViewShim();

  /// Registers [handler] on the channel for this test and records every call into the returned list.
  List<MethodCall> mockChannel(Object? Function(MethodCall call) handler) {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    return calls;
  }

  test('D1: the probes answer what the channel answers, one call each', () async {
    final calls = mockChannel((_) => true);

    expect(await shim.isWebViewAvailable(), isTrue);
    expect(await shim.isMultiProfileSupported(), isTrue);
    expect(calls.map((c) => c.method), ['isWebViewAvailable', 'isMultiProfileSupported']);
  });

  group('D2: a null answer, a platform error or no plugin gives false', () {
    Future<void> expectAllFalse() async {
      expect(await shim.isWebViewAvailable(), isFalse);
      expect(await shim.isMultiProfileSupported(), isFalse);
      expect(await shim.deleteProfile('hb-abc'), isFalse);
    }

    test('null', () async {
      mockChannel((_) => null);
      await expectAllFalse();
    });

    test('PlatformException', () async {
      mockChannel((_) => throw PlatformException(code: 'x'));
      await expectAllFalse();
    });

    test('MissingPluginException', () async {
      await expectAllFalse();
    });
  });

  test('D3: setProfile sends the id and name, and a platform error comes through', () async {
    final calls = mockChannel((_) => null);
    await shim.setProfile(42, 'hb-abc');
    expect(calls.single.method, 'setProfile');
    expect(calls.single.arguments, {'id': 42, 'name': 'hb-abc'});

    mockChannel((_) => throw PlatformException(code: 'PROFILE_REFUSED'));
    await expectLater(shim.setProfile(42, 'hb-abc'), throwsA(isA<PlatformException>()));
  });

  test('D4: tap sends the id and position, and an error comes through', () async {
    final calls = mockChannel((_) => null);
    await shim.tap(42, 25.0, 50.0);
    expect(calls.single.method, 'tap');
    expect(calls.single.arguments, {'id': 42, 'x': 25.0, 'y': 50.0});

    mockChannel((_) => throw PlatformException(code: 'NO_SUCH_WEBVIEW'));
    await expectLater(shim.tap(42, 25.0, 50.0), throwsA(isA<PlatformException>()));
  });

  test('D4b: wheel sends the id, position and distance, and an error comes through', () async {
    final calls = mockChannel((_) => null);
    await shim.wheel(42, 25.0, 50.0, -30.0);
    expect(calls.single.method, 'wheel');
    expect(calls.single.arguments, {'id': 42, 'x': 25.0, 'y': 50.0, 'dy': -30.0});

    mockChannel((_) => throw PlatformException(code: 'NO_SUCH_WEBVIEW'));
    await expectLater(shim.wheel(42, 25.0, 50.0, -30.0), throwsA(isA<PlatformException>()));
  });

  test('D5: deleteProfile sends the name and answers the bool', () async {
    for (final answer in [true, false]) {
      final calls = mockChannel((_) => answer);
      expect(await shim.deleteProfile('hb-abc'), answer);
      expect(calls.single.method, 'deleteProfile');
      expect(calls.single.arguments, {'name': 'hb-abc'});
    }
  });
}
