// The webview_flutter packages of the in-app browser (docs/decisions.md D40) are exact pins: pubspec.yaml names
// each at one version with no range, and pubspec.lock resolves that version from pub.dev (D12, HoleBridge-hb5.8.26).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _pins = {
  'webview_flutter': '4.14.1',
  'webview_flutter_android': '4.14.1',
  'webview_flutter_wkwebview': '3.27.2',
  'webview_flutter_platform_interface': '2.15.1',
};

/// The lines of the dependencies block of pubspec.yaml, up to the next top-level key.
List<String> _dependencyLines(String pubspec) {
  final lines = pubspec.split('\n');
  final start = lines.indexOf('dependencies:');
  expect(start, isNot(-1), reason: 'pubspec.yaml has a dependencies block');
  final out = <String>[];
  for (final line in lines.skip(start + 1)) {
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) break;
    out.add(line);
  }
  return out;
}

void main() {
  // flutter test runs with app/ as the working directory.
  final pubspec = File('pubspec.yaml').readAsStringSync();
  final lock = File('pubspec.lock').readAsStringSync();

  test('W1: pubspec.yaml pins each webview package at its exact version', () {
    for (final MapEntry(key: name, value: version) in _pins.entries) {
      expect(
        RegExp('^  ${RegExp.escape(name)}: ${RegExp.escape(version)}( *#.*)?\$', multiLine: true).hasMatch(pubspec),
        isTrue,
        reason: '$name: $version',
      );
    }
  });

  test('W2: pubspec.lock resolves each webview package from pub.dev at the pinned version', () {
    for (final MapEntry(key: name, value: version) in _pins.entries) {
      final entry = RegExp(
        '^  ${RegExp.escape(name)}:\\n((?:    .*\\n)+)',
        multiLine: true,
      ).firstMatch(lock)?.group(1);
      expect(entry, isNotNull, reason: '$name is in pubspec.lock');
      expect(entry, contains('source: hosted'), reason: '$name comes from pub.dev');
      expect(entry, contains('version: "$version"'), reason: '$name resolves to $version');
    }
  });

  test('W3: no webview dependency line holds a range, a path or a git source', () {
    final lines = _dependencyLines(pubspec);
    for (final name in _pins.keys) {
      final at = lines.indexWhere((line) => line.startsWith('  $name:'));
      expect(at, isNot(-1), reason: '$name is a dependency');
      // The entry's own line and any lines indented under it.
      final entry = [
        lines[at],
        for (final line in lines.skip(at + 1).takeWhile((line) => line.startsWith('    '))) line,
      ];
      for (final line in entry) {
        final code = line.split('#').first;
        for (final bad in ['^', '~', '>', '<', 'any', 'path:', 'git:']) {
          expect(code.contains(bad), isFalse, reason: '$name: "$line" holds "$bad"');
        }
      }
    }
  });
}
