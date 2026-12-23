// Tests of the WebView adapter's certificate path (HoleBridge-hb5.8.29): SSL errors reach the browser screen's
// onCertificate once per pending leaf certificate, only for the service's own host, and fail closed otherwise.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/webview_certificate.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../helpers/fake_ssl_error.dart';

/// Leaf DER A and B. Each call makes a new Uint8List, so equal bytes in different objects count as one leaf.
Uint8List _a() => Uint8List.fromList([1, 2, 3]);
Uint8List _b() => Uint8List.fromList([4, 5, 6]);

/// The browser screen's onCertificate: it records each call and answers when the test completes its Completer.
class _Screen {
  final List<(Uint8List, bool)> calls = [];
  final List<Completer<bool>> answers = [];

  Future<bool> onCertificate(Uint8List certDer, bool platformTrusted) {
    calls.add((certDer, platformTrusted));
    final answer = Completer<bool>();
    answers.add(answer);
    return answer.future;
  }
}

/// A gate whose own host is 127.0.0.1 unless [ownHost] says otherwise, reading the host from the fake error.
SslErrorGate _gate(
  _Screen screen, {
  String? Function()? ownHost,
  String? Function(PlatformSslAuthError error)? errorHost,
  Future<bool> Function(Uint8List certDer, bool platformTrusted)? onCertificate,
}) => SslErrorGate(
  onCertificate: onCertificate ?? screen.onCertificate,
  ownHost: ownHost ?? () => '127.0.0.1',
  errorHost: errorHost ?? (error) => (error as FakeSslError).host,
);

void main() {
  test('G1: an error about the own host whose certificate the screen trusts proceeds', () async {
    final screen = _Screen();
    final gate = _gate(screen);
    final error = FakeSslError(der: _a());

    final handled = gate.handle(error);
    await pumpEventQueue();

    expect(screen.calls, hasLength(1));
    expect(screen.calls.single.$1, _a(), reason: 'the leaf DER');
    expect(screen.calls.single.$2, isFalse, reason: 'a chain the platform trusts never arrives here');
    screen.answers.single.complete(true);
    await handled;
    expect(error.calls, ['proceed']);
  });

  test('G2: a certificate the screen refuses is cancelled', () async {
    final screen = _Screen();
    final gate = _gate(screen);
    final error = FakeSslError(der: _a());

    final handled = gate.handle(error);
    await pumpEventQueue();
    screen.answers.single.complete(false);
    await handled;

    expect(error.calls, ['cancel']);
  });

  test('G3: an error without a leaf certificate is cancelled without asking', () async {
    for (final error in [FakeSslError(noCertificate: true), FakeSslError(), FakeSslError(der: Uint8List(0))]) {
      final screen = _Screen();
      await _gate(screen).handle(error);

      expect(error.calls, ['cancel']);
      expect(screen.calls, isEmpty);
    }
  });

  test('G4: an error about another host is cancelled without asking', () async {
    final screen = _Screen();
    final error = FakeSslError(der: _a(), host: 'other.example');

    await _gate(screen).handle(error);

    expect(error.calls, ['cancel']);
    expect(screen.calls, isEmpty);
  });

  test('G5: an unknown error host, or no own host yet, fails closed', () async {
    final unknownHost = FakeSslError(der: _a());
    final screen = _Screen();
    await _gate(screen, errorHost: (_) => null).handle(unknownHost);
    expect(unknownHost.calls, ['cancel']);

    final noLoadYet = FakeSslError(der: _a());
    await _gate(screen, ownHost: () => null).handle(noLoadYet);
    expect(noLoadYet.calls, ['cancel']);

    expect(screen.calls, isEmpty);
  });

  test('G6: the own host matches without case', () async {
    final screen = _Screen();
    final gate = _gate(screen, ownHost: () => 'Web.Example');
    final error = FakeSslError(der: _a(), host: 'web.example');

    final handled = gate.handle(error);
    await pumpEventQueue();
    expect(screen.calls, hasLength(1));
    screen.answers.single.complete(true);
    await handled;

    expect(error.calls, ['proceed']);
  });

  test('G7: errors with the same leaf while one call is pending share that call and its answer', () async {
    for (final answer in [true, false]) {
      final screen = _Screen();
      final gate = _gate(screen);
      final errors = [FakeSslError(der: _a()), FakeSslError(der: _a()), FakeSslError(der: _a())];

      final handled = [for (final error in errors) gate.handle(error)];
      await pumpEventQueue();
      expect(screen.calls, hasLength(1), reason: 'one dialog for one leaf');
      screen.answers.single.complete(answer);
      await Future.wait(handled);

      for (final error in errors) {
        expect(error.calls, [answer ? 'proceed' : 'cancel'], reason: 'answer $answer');
      }
    }
  });

  test('G8: two leaves pending together are asked and answered apart', () async {
    final screen = _Screen();
    final gate = _gate(screen);
    final a = FakeSslError(der: _a());
    final b = FakeSslError(der: _b());

    final handled = [gate.handle(a), gate.handle(b)];
    await pumpEventQueue();
    expect(screen.calls, hasLength(2));
    for (var i = 0; i < 2; i++) {
      screen.answers[i].complete(listEquals(screen.calls[i].$1, _a()));
    }
    await Future.wait(handled);

    expect(a.calls, ['proceed']);
    expect(b.calls, ['cancel']);
  });

  test('G9: a leaf whose call has completed is asked again: answers are not cached here', () async {
    final screen = _Screen();
    final gate = _gate(screen);

    final first = gate.handle(FakeSslError(der: _a()));
    await pumpEventQueue();
    screen.answers.single.complete(true);
    await first;
    final second = gate.handle(FakeSslError(der: _a()));
    await pumpEventQueue();

    expect(screen.calls, hasLength(2));
    screen.answers.last.complete(true);
    await second;
  });

  test('G10: an onCertificate that throws or fails cancels every pending error with that leaf', () async {
    final screen = _Screen();
    final throwing = FakeSslError(der: _a());
    await expectLater(
      _gate(screen, onCertificate: (_, _) => throw StateError('screen failed')).handle(throwing),
      completes,
    );
    expect(throwing.calls, ['cancel']);

    final gate = _gate(screen);
    final errors = [FakeSslError(der: _a()), FakeSslError(der: _a())];
    final handled = [for (final error in errors) gate.handle(error)];
    await pumpEventQueue();
    screen.answers.single.completeError(StateError('screen failed'));
    await expectLater(Future.wait(handled), completes);
    for (final error in errors) {
      expect(error.calls, ['cancel']);
    }
  });

  test('G11: a proceed that throws does not stop the other errors that share the answer', () async {
    final screen = _Screen();
    final gate = _gate(screen);
    final failing = FakeSslError(der: _a(), throwOnProceed: true);
    final other = FakeSslError(der: _a());

    final handled = [gate.handle(failing), gate.handle(other)];
    await pumpEventQueue();
    screen.answers.single.complete(true);

    await expectLater(Future.wait(handled), completes);
    expect(other.calls, ['proceed']);
  });

  test('G12: hasReported tells whether an error about a host was seen, without case', () async {
    final screen = _Screen();
    final gate = _gate(screen);

    expect(gate.hasReported('127.0.0.1'), isFalse);
    await gate.handle(FakeSslError(noCertificate: true));
    expect(gate.hasReported('127.0.0.1'), isTrue, reason: 'also when it was cancelled for no certificate');

    await gate.handle(FakeSslError(der: _a(), host: 'Other.Example'));
    expect(gate.hasReported('other.example'), isTrue, reason: 'also for another host');
    expect(gate.hasReported('OTHER.EXAMPLE'), isTrue, reason: 'compared without case');
    expect(gate.hasReported('never.example'), isFalse);
  });

  test('G13: dispose cancels what is pending, ignores a later answer, and cancels later errors at once', () async {
    final screen = _Screen();
    final gate = _gate(screen);
    final pending = FakeSslError(der: _a());

    final handled = gate.handle(pending);
    await pumpEventQueue();
    gate.dispose();
    await pumpEventQueue();
    expect(pending.calls, ['cancel']);

    screen.answers.single.complete(true);
    await handled;
    await pumpEventQueue();
    expect(pending.calls, ['cancel'], reason: 'the late answer does not proceed');

    final late = FakeSslError(der: _a());
    await gate.handle(late);
    expect(late.calls, ['cancel']);
    expect(screen.calls, hasLength(1), reason: 'no call after dispose');
  });

  test('G14: the gate prints nothing', () async {
    final printed = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) => printed.add(message ?? '');
    try {
      await runZoned(
        () async {
          // G1
          final screen = _Screen();
          final gate = _gate(screen);
          final one = gate.handle(FakeSslError(der: _a()));
          await pumpEventQueue();
          screen.answers.single.complete(true);
          await one;
          // G3
          await gate.handle(FakeSslError(noCertificate: true));
          // G7
          final shared = [gate.handle(FakeSslError(der: _b())), gate.handle(FakeSslError(der: _b()))];
          await pumpEventQueue();
          screen.answers.last.complete(false);
          await Future.wait(shared);
          // G10
          await _gate(screen, onCertificate: (_, _) => throw StateError('screen failed')).handle(FakeSslError(der: _a()));
        },
        zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => printed.add(line)),
      );
    } finally {
      debugPrint = previous;
    }

    expect(printed, isEmpty);
  });

  test('G16: a leaf whose call failed is asked again by the next error', () async {
    final screen = _Screen();
    final gate = _gate(screen);

    final first = gate.handle(FakeSslError(der: _a()));
    await pumpEventQueue();
    screen.answers.single.completeError(StateError('screen failed'));
    await first;
    final next = FakeSslError(der: _a());
    final second = gate.handle(next);
    await pumpEventQueue();

    expect(screen.calls, hasLength(2));
    screen.answers.last.complete(true);
    await second;
    expect(next.calls, ['proceed']);
  });

  test('G15: platformSslErrorHost knows no other class than the Android and WebKit errors', () {
    expect(platformSslErrorHost(FakeSslError(der: _a())), isNull);
  });
}
