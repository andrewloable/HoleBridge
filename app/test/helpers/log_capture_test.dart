// The shared log capture (test/helpers/log_capture.dart) sees every channel, passes nothing on, and restores
// every hook. testWidgets without pumping, so flutter_test checks that no hook is left changed.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'log_capture.dart';

void main() {
  testWidgets('debugPrint is captured', (tester) async {
    await capturing(() async => debugPrint('x-line'));
    expect(capturedLines, contains('x-line'));
  });

  testWidgets('print is captured', (tester) async {
    // ignore: avoid_print
    await capturing(() async => print('x-print'));
    expect(capturedLines, contains('x-print'));
  });

  testWidgets('stdout and stderr are captured', (tester) async {
    await capturing(() async {
      stdout.writeln('x-out');
      stderr.writeln('x-err');
    });
    expect(capturedLines, containsAll(['x-out', 'x-err']));
  });

  testWidgets('a FlutterError report of the sentinel is captured and not passed on', (tester) async {
    await capturing(() async => FlutterError.reportError(const FlutterErrorDetails(exception: flutterErrorSentinel)));
    expect(capturedLines.any((line) => line.contains(flutterErrorSentinel)), isTrue);
  });

  testWidgets('expectCaptureWorks passes inside capturing and leaves the lines empty', (tester) async {
    await capturing(() async => expectCaptureWorks());
    expect(capturedLines, isEmpty);
  });

  testWidgets('every hook is restored', (tester) async {
    final debugPrintBefore = debugPrint;
    final onErrorBefore = FlutterError.onError;

    await capturing(() async => debugPrint('x-line'));

    expect(identical(debugPrint, debugPrintBefore), isTrue);
    expect(identical(FlutterError.onError, onErrorBefore), isTrue);
  });

  testWidgets('capturing clears the lines of an earlier run', (tester) async {
    capturedLines.add('earlier');
    await capturing(() async {});
    expect(capturedLines, isEmpty);
  });
}
