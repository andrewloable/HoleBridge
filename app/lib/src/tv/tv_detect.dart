// Detects whether the app runs on an Android TV. Android and Android TV share one APK, so the answer
// comes from Android at run time, through the method channel of MainActivity (DeviceChannel.kt).
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';

/// The method channel that answers the device questions. Its method isTv answers a bool.
const String deviceChannelName = 'holebridge/device';

const _device = MethodChannel(deviceChannelName);

/// Whether the app runs on a TV. Only Android has TVs, so any other platform answers false without
/// asking the channel. On Android, a platform error, a missing channel or a null answer is false.
///
/// [platform] defaults to the platform the app runs on; tests pass it.
Future<bool> detectTv({TargetPlatform? platform}) async {
  if ((platform ?? defaultTargetPlatform) != TargetPlatform.android) return false;
  try {
    return await _device.invokeMethod<bool>('isTv') ?? false;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}
