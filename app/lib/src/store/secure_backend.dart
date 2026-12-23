import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The secure storage the host store writes to: string values under string keys
/// (docs/architecture.md#state-status-and-logs). The production backend is the platform's secure
/// storage; tests inject an in-memory fake. Nothing else in the app may keep these values.
abstract class SecureBackend {
  Future<String?> read(String k);

  Future<void> write(String k, String v);

  Future<void> delete(String k);
}

/// The platform's secure storage could not be opened (HB-STORE-UNAVAILABLE): a locked keychain, or a Linux desktop with no
/// password store. It carries no detail, because a platform's message can name an entry.
class StoreUnavailable implements Exception {
  const StoreUnavailable();
}

/// The production backend: the platform's secure storage (Keychain on Apple platforms, Keystore-backed
/// storage on Android, the desktop equivalents).
///
/// On macOS it uses the legacy Keychain. The data-protection Keychain needs a keychain-access-groups
/// entitlement and a provisioning profile, and this app shares nothing with another app of its own.
class SecureStorageBackend implements SecureBackend {
  SecureStorageBackend([FlutterSecureStorage? storage])
    : _storage =
          storage ??
          const FlutterSecureStorage(mOptions: MacOsOptions(usesDataProtectionKeychain: false));

  final FlutterSecureStorage _storage;

  Future<T> _open<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on PlatformException {
      throw const StoreUnavailable();
    }
  }

  @override
  Future<String?> read(String k) => _open(() => _storage.read(key: k));

  @override
  Future<void> write(String k, String v) => _open(() => _storage.write(key: k, value: v));

  @override
  Future<void> delete(String k) => _open(() => _storage.delete(key: k));
}
