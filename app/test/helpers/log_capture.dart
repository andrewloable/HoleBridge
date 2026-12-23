// The log capture of the Flutter tests: routes every channel a log line can take (debugPrint, print,
// FlutterError reports, dart:io stdout and stderr) into [capturedLines], so a test can prove that no key,
// application key or handoff secret was printed (docs/security.md, rules 1 and 5).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// What the capture wrote while a flow ran: debugPrint, print, FlutterError reports, stdout and stderr.
final List<String> capturedLines = [];

/// The text of the FlutterError sentinel. The capture does not pass it on to the handler that was set before.
const String flutterErrorSentinel = 'sentinel: FlutterError';

/// A stdout or stderr that keeps each text written to it in [_sink] instead of the console. The flows write
/// only these members. Every other member goes to noSuchMethod, which returns null.
class _CapturingStdout implements Stdout {
  _CapturingStdout(this._sink);

  final List<String> _sink;

  @override
  void write(Object? object) => _sink.add('$object');

  @override
  void writeln([Object? object = '']) => _sink.add('$object');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _sink.add(objects.join(separator));

  @override
  void writeCharCode(int charCode) => _sink.add(String.fromCharCode(charCode));

  @override
  void add(List<int> data) => _sink.add(utf8.decode(data, allowMalformed: true));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Runs [flow] with every channel a line can take routed into [capturedLines]: debugPrint, print (a zone spec),
/// FlutterError reports (FlutterError.onError), and dart:io stdout and stderr (IOOverrides). Each hook is
/// restored before this returns: flutter_test fails a test that leaves one changed.
Future<void> capturing(Future<void> Function() flow) async {
  capturedLines.clear();
  final debugPrintBefore = debugPrint;
  final onErrorBefore = FlutterError.onError;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) capturedLines.add(message);
  };
  FlutterError.onError = (details) {
    capturedLines.add(details.toString());
    capturedLines.add(details.exceptionAsString());
    // Any other report also goes to the handler that was set before, so a widget test still fails on a
    // framework error, as it does without the capture. The sentinel goes to the capture only.
    if (details.exception != flutterErrorSentinel) onErrorBefore?.call(details);
  };
  try {
    await IOOverrides.runZoned(
      () => runZoned(
        flow,
        zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => capturedLines.add(line)),
      ),
      stdout: () => _CapturingStdout(capturedLines),
      stderr: () => _CapturingStdout(capturedLines),
    );
  } finally {
    debugPrint = debugPrintBefore;
    FlutterError.onError = onErrorBefore;
  }
}

/// Proves the capture sees every channel, so that an empty capture means that no line was printed. Each
/// sentinel must appear in the capture (a FlutterError report adds more than one line, so this checks by
/// containment), and the capture is cleared after.
void expectCaptureWorks() {
  debugPrint('sentinel: debugPrint');
  // The app never calls print; the sentinel uses it only to prove the zone capture sees it.
  // ignore: avoid_print
  print('sentinel: print');
  FlutterError.reportError(FlutterErrorDetails(exception: flutterErrorSentinel));
  stdout.writeln('sentinel: stdout');
  stderr.writeln('sentinel: stderr');
  for (final sentinel in [
    'sentinel: debugPrint',
    'sentinel: print',
    flutterErrorSentinel,
    'sentinel: stdout',
    'sentinel: stderr',
  ]) {
    expect(
      capturedLines.any((line) => line.contains(sentinel)),
      isTrue,
      reason: 'the capture sees "$sentinel"',
    );
  }
  capturedLines.clear();
}
