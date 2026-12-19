// The pure-Dart half of the in-app browser's platform adapter (docs/architecture.md#the-in-app-browser):
// the PlatformCaps for this device, and the names the platform stores need, derived from the store id
// that PlatformProfiles passes to openStore.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'browser_mode.dart';

/// The PlatformCaps for a device, from the platform and what its WebView probe reported.
///
/// Linux and Fuchsia have no first-party WebView in Flutter, so the inputs are ignored there. Only
/// Android has TVs, so isTv is false on every other platform.
PlatformCaps platformCaps({
  required TargetPlatform platform,
  required bool isTv,
  required bool webViewAvailable,
  required bool perServiceStorage,
}) {
  if (platform == TargetPlatform.linux || platform == TargetPlatform.fuchsia) {
    return PlatformCaps(
      hasWebView: false,
      perServiceStorage: false,
      isTv: false,
      isLinuxDesktop: platform == TargetPlatform.linux,
    );
  }
  return PlatformCaps(
    hasWebView: webViewAvailable,
    perServiceStorage: webViewAvailable && perServiceStorage,
    isTv: platform == TargetPlatform.android && isTv,
    isLinuxDesktop: false,
  );
}

/// The profile name for a store id on platforms that restrict names (Android multi-profile
/// WebView, WebView2 profiles). A deterministic "hb-" plus 32 hex characters.
///
/// The name is a hash of the store id, so it reveals neither the host id nor the service name.
String storeProfileName(String storeId) =>
    'hb-${_hex(_digest(storeId)).substring(0, 32)}';

/// A UUID for a store id, for platforms that need one (WKWebsiteDataStore forIdentifier).
///
/// It takes the first 16 bytes of the SHA-256 of the store id and sets the version and variant bits
/// as a name-based RFC 4122 UUID does (version 5). It is not an RFC 4122 UUIDv5, which hashes with
/// SHA-1.
String storeUuid(String storeId) {
  final bytes = _digest(storeId).take(16).toList();
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = _hex(bytes);
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20, 32)}';
}

List<int> _digest(String storeId) => sha256.convert(utf8.encode(storeId)).bytes;

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
