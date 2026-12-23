import 'package:crypto/crypto.dart';

import 'normalize.dart';

/// The short form of a host's identity that people compare (docs/security.md#the-hosts-identity): the first 80 bits of
/// the SHA-256 of its public key, as 16 symbols in groups of four, as `holebridge key` prints it. [identity] is the
/// public key as 64 hex digits.
String fingerprint(String identity) {
  final publicKey = [
    for (var i = 0; i < identity.length; i += 2) int.parse(identity.substring(i, i + 2), radix: 16),
  ];
  final hex = '${sha256.convert(publicKey)}'.substring(0, 20);
  final bits = BigInt.parse(hex, radix: 16).toRadixString(2).padLeft(80, '0');
  return [
    for (var group = 0; group < 80; group += 20)
      [
        for (var at = group; at < group + 20; at += 5)
          keyAlphabet[int.parse(bits.substring(at, at + 5), radix: 2)],
      ].join(),
  ].join('-');
}
