/// Key normalization for the 9-symbol key and the 18-symbol strong key (docs/security.md#the-key).
///
/// Thrown by [normalizeKey] when input is not a valid key. [reason] is 'length' when the input
/// has neither 9 nor 18 symbols, and 'character' when a symbol is outside the Crockford alphabet (U included).
class KeyFormatException implements Exception {
  const KeyFormatException({required this.reason});

  final String reason;
}

/// The Crockford Base32 alphabet a key is written in: no I, L, O or U.
const keyAlphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const _confusable = {'O': '0', 'I': '1', 'L': '1'};

/// Normalizes typed key input to its 9 or 18 canonical symbols. Throws [KeyFormatException].
///
/// Case is ignored, ASCII dashes and spaces are dropped, O reads as 0, and I and L read as 1. Symbols
/// are counted as code points. A length fault is reported before a character fault.
String normalizeKey(String input) {
  final symbols = [
    for (final symbol in input.runes.map(String.fromCharCode))
      if (symbol != '-' && symbol != ' ') _canonical(symbol),
  ];
  if (symbols.length != 9 && symbols.length != 18) {
    throw const KeyFormatException(reason: 'length');
  }
  if (!symbols.every((symbol) => keyAlphabet.contains(symbol))) {
    throw const KeyFormatException(reason: 'character');
  }
  return symbols.join();
}

/// Formats a normalized key in groups of three, for example 7KQ-M4X-9TR.
String formatKey(String normalized) {
  if (normalized.length != 9 && normalized.length != 18) {
    throw ArgumentError('a normalized key has 9 or 18 symbols');
  }
  return [for (var i = 0; i < normalized.length; i += 3) normalized.substring(i, i + 3)].join('-');
}

/// True when [input] normalizes to a valid key.
bool isCompleteKey(String input) {
  try {
    normalizeKey(input);
    return true;
  } on KeyFormatException {
    return false;
  }
}

/// One symbol in canonical form. Only ASCII letters change case: a non-ASCII character that
/// uppercases to an ASCII one (dotless i, long s) stays outside the alphabet.
String _canonical(String symbol) {
  final upper = symbol.codeUnits.every((unit) => unit < 0x80) ? symbol.toUpperCase() : symbol;
  return _confusable[upper] ?? upper;
}
