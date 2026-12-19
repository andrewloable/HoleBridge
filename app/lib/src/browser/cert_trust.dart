// Trust on first use for self-signed HTTPS in the in-app browser (docs/architecture.md#the-in-app-browser,
// docs/security.md#service-certificate-trust-on-first-use).
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../store/host_store.dart';

/// What the browser does with the certificate a service presents.
sealed class TrustDecision {
  const TrustDecision();
}

/// The certificate may be used: the platform trusts it, or it matches the pin of this service.
final class TrustAllow extends TrustDecision {
  const TrustAllow();
}

/// No pin and no platform trust: the browser shows [fingerprint] and asks once.
final class TrustAskFirstUse extends TrustDecision {
  const TrustAskFirstUse(this.fingerprint);

  /// SHA-256 of the certificate's DER, as colon-separated hex.
  final String fingerprint;
}

/// The pinned certificate changed: the browser warns and shows both fingerprints.
final class TrustWarnChanged extends TrustDecision {
  const TrustWarnChanged(this.oldFingerprint, this.newFingerprint);

  /// The fingerprint that is pinned.
  final String oldFingerprint;

  /// The fingerprint of the certificate the service presents now.
  final String newFingerprint;
}

/// Trust on first use, per host and service. Pins are kept in the [HostStore] given to the
/// constructor, one per service of a host.
class CertTrust {
  CertTrust(this._store);

  final HostStore _store;

  /// Decides what to do with [certDer], the certificate of [service] on [hostId].
  ///
  /// A platform-trusted certificate is allowed without looking at the pin. A pin that is still
  /// stored for the service stays where it is: it is neither checked nor removed, so it applies
  /// again if the platform stops trusting the certificate. Otherwise a matching pin allows it, a
  /// different pin warns, and no pin asks with the fingerprint. Never writes a pin, so a changed
  /// certificate cannot be accepted silently.
  Future<TrustDecision> decide(
    String hostId,
    String service,
    Uint8List certDer,
    bool platformTrusted,
  ) async {
    if (platformTrusted) return const TrustAllow();
    final presented = _fingerprint(certDer);
    final pinned = await _store.certPins(hostId, service);
    if (pinned == null) return TrustAskFirstUse(presented);
    if (pinned == presented) return const TrustAllow();
    return TrustWarnChanged(pinned, presented);
  }

  /// Pins the fingerprint of [certDer] for [service] on [hostId], replacing any earlier pin.
  /// Throws a StateError for an unknown host.
  Future<void> pin(String hostId, String service, Uint8List certDer) =>
      _store.savePin(hostId, service, _fingerprint(certDer));

  /// Removes the pin of [service] on [hostId], so the next certificate asks again.
  Future<void> unpin(String hostId, String service) =>
      _store.removePin(hostId, service);
}

/// SHA-256 of [der], as upper-case hex pairs joined by colons.
String _fingerprint(Uint8List der) => sha256
    .convert(der)
    .bytes
    .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
    .join(':');
