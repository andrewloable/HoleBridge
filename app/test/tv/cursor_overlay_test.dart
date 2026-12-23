// Widget tests for the D-pad cursor over the in-app browser (docs/architecture.md#the-in-app-browser,
// docs/decisions.md D24; the TEST half of HoleBridge-hb5.4.3). The remote's keys are sent with
// sendKeyDownEvent and sendKeyUpEvent, and time passes only through tester.pump, so every hold lasts
// exactly as long as the test says. The overlay's taps and scrolls go to a fake CursorController, and the
// pointer is found by its key.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/tv/cursor_overlay.dart';
import 'package:holebridge/src/tv/tv_focus.dart';

/// The overlay's size. With its offset it fits the test surface (800 by 600), so the pointer is on screen.
const _overlaySize = Size(760, 520);

/// Where the overlay starts on the screen. A tap in screen coordinates would then differ from one in the
/// overlay's own coordinates, and the tests would catch it.
const _overlayOffset = Offset(40, 30);

/// The overlay's bounds, in its own coordinates.
final _bounds = Offset.zero & _overlaySize;

/// The key of the pointer's box (cursor_overlay.dart).
const _pointerKey = ValueKey<String>('cursor-pointer');

/// One frame of the fake clock.
const _step = Duration(milliseconds: 20);

/// Records every tap and scroll the overlay sends.
class _FakeCursorController implements CursorController {
  final List<Offset> taps = [];
  final List<double> scrolls = [];
  final List<Offset> scrollPositions = [];

  @override
  Future<void> tap(Offset position) async {
    taps.add(position);
  }

  @override
  Future<void> scroll(double dy, Offset position) async {
    scrolls.add(dy);
    scrollPositions.add(position);
  }
}

/// The overlay over a blank page, in a Material app as the real screens are. The speeds are slow enough
/// that the pointer does not reach an edge in the tests that only measure it.
Widget _host(
  CursorController controller, {
  double initialSpeed = 20,
  double maxSpeed = 120,
  Duration rampDuration = const Duration(seconds: 1),
  Duration longPressDelay = const Duration(milliseconds: 500),
}) {
  return MaterialApp(
    home: Scaffold(
      body: Padding(
        padding: EdgeInsets.only(
          left: _overlayOffset.dx,
          top: _overlayOffset.dy,
        ),
        child: SizedBox.fromSize(
          size: _overlaySize,
          child: CursorOverlay(
            controller: controller,
            initialSpeed: initialSpeed,
            maxSpeed: maxSpeed,
            rampDuration: rampDuration,
            longPressDelay: longPressDelay,
            child: const ColoredBox(color: Colors.white),
          ),
        ),
      ),
    ),
  );
}

/// Pumps [host] and stops the test at the first error the pump reports. The framework catches an error thrown
/// while the overlay is built and lets the test body run on, where the finders then fail with a second error.
/// Rethrowing here means a test fails once, with the error of the overlay itself.
Future<void> _pumpOverlay(WidgetTester tester, Widget host) async {
  await tester.pumpWidget(host);
  final error = tester.takeException();
  if (error != null) throw error;
}

/// The pointer's box, in the overlay's own coordinates.
Rect _pointer(WidgetTester tester) {
  final overlay = tester.getRect(find.byType(CursorOverlay));
  return tester.getRect(find.byKey(_pointerKey)).shift(-overlay.topLeft);
}

/// Lets [duration] pass in frames of [_step], with whatever keys the test holds. Returns the pointer's box
/// after each frame.
Future<List<Rect>> _pump(WidgetTester tester, Duration duration) async {
  final boxes = <Rect>[];
  final frames = duration.inMilliseconds ~/ _step.inMilliseconds;
  for (var i = 0; i < frames; i++) {
    await tester.pump(_step);
    boxes.add(_pointer(tester));
  }
  return boxes;
}

/// Presses and releases [key], then lets one frame pass so that anything the press starts can run.
Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  await tester.pump(_step);
}

/// Matches an offset within half a pixel of [expected].
Matcher _at(Offset expected) => predicate<Offset>(
  (actual) => (actual - expected).distance < 0.5,
  'an offset within 0.5 px of $expected',
);

/// Expects [box] to lie inside the overlay's bounds, to within half a pixel.
void _expectInside(Rect box) {
  expect(
    box.left,
    greaterThanOrEqualTo(_bounds.left - 0.5),
    reason: 'left edge of $box',
  );
  expect(
    box.top,
    greaterThanOrEqualTo(_bounds.top - 0.5),
    reason: 'top edge of $box',
  );
  expect(
    box.right,
    lessThanOrEqualTo(_bounds.right + 0.5),
    reason: 'right edge of $box',
  );
  expect(
    box.bottom,
    lessThanOrEqualTo(_bounds.bottom + 0.5),
    reason: 'bottom edge of $box',
  );
}

/// Holds [key] for [frames] frames of [_step] and returns the pointer's centre after each frame (the first
/// entry is the centre before the key goes down). With [repeatEvery], a key repeat event follows every that
/// many frames, as an Android TV remote sends while a key is held.
Future<List<Offset>> _hold(
  WidgetTester tester,
  LogicalKeyboardKey key,
  int frames, {
  int repeatEvery = 0,
}) async {
  final centres = <Offset>[_pointer(tester).center];
  await tester.sendKeyDownEvent(key);
  for (var i = 1; i <= frames; i++) {
    await tester.pump(_step);
    if (repeatEvery > 0 && i % repeatEvery == 0) {
      await tester.sendKeyRepeatEvent(key);
    }
    centres.add(_pointer(tester).center);
  }
  await tester.sendKeyUpEvent(key);
  return centres;
}

/// A home page with a second page pushed over it. The second page has the overlay in it, under a recorder
/// that notes every key the overlay left unhandled. Returns that list.
Future<List<LogicalKeyboardKey>> _pumpPushedOverlay(
  WidgetTester tester,
  CursorController controller,
) async {
  final unhandled = <LogicalKeyboardKey>[];
  await tester.pumpWidget(const MaterialApp(home: Text('home')));
  unawaited(
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push<void>(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              body: Focus(
                canRequestFocus: false,
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent) unhandled.add(event.logicalKey);
                  return KeyEventResult.ignored;
                },
                child: CursorOverlay(
                  controller: controller,
                  child: const ColoredBox(color: Colors.white),
                ),
              ),
            ),
          ),
        ),
  );
  await tester.pumpAndSettle();
  final error = tester.takeException();
  if (error != null) throw error;
  return unhandled;
}

void main() {
  // TEST CASE 1: pressing right moves the pointer right; holding accelerates up to a maximum.
  testWidgets(
    '1. pressing right moves the pointer right; holding accelerates up to a maximum',
    (tester) async {
      final controller = _FakeCursorController();
      await _pumpOverlay(tester, _host(controller));
      final start = _pointer(tester).center;
      expect(
        start,
        _at(_bounds.center),
        reason: 'the pointer starts at the centre',
      );

      // Hold right for 3 s. track[i] is the pointer's centre after i frames (track[0] is the start).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      final track = [
        start,
        ...(await _pump(
          tester,
          const Duration(seconds: 3),
        )).map((box) => box.center),
      ];

      // A press starts the pointer moving at once: within two frames (40 ms) it has moved, and only sideways.
      expect(
        track[2].dx,
        greaterThan(start.dx),
        reason: 'a press starts the pointer moving at once',
      );
      for (final p in track) {
        expect(
          p.dy,
          closeTo(start.dy, 0.5),
          reason: 'a right press does not move the pointer up or down',
        );
      }

      // The speed rises through the ramp: 0.8 s to 1.0 s moves more than twice as far as 0 s to 0.2 s.
      double moved(int fromFrame, int toFrame) =>
          track[toFrame].dx - track[fromFrame].dx;
      expect(
        moved(40, 50),
        greaterThan(2 * moved(0, 10)),
        reason: 'the pointer speeds up while the key is held',
      );

      // After the ramp (1 s) the speed is capped at 120 px/s: each 0.5 s moves 60 px, and no frame moves faster
      // than the cap (120 px/s for 20 ms is 2.4 px; 2.52 px allows 5%).
      expect(
        moved(100, 125),
        closeTo(60, 3),
        reason: 'the speed reaches maxSpeed',
      );
      expect(
        moved(125, 150),
        closeTo(60, 3),
        reason: 'the speed stays at maxSpeed and does not go past it',
      );
      for (var i = 1; i < track.length; i++) {
        expect(
          track[i].dx - track[i - 1].dx,
          lessThanOrEqualTo(120 * 0.02 * 1.05),
          reason: 'no frame moves faster than maxSpeed (frame $i)',
        );
      }

      // Releasing the key stops the pointer.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      final afterRelease = await _pump(
        tester,
        const Duration(milliseconds: 200),
      );
      for (final box in afterRelease) {
        expect(
          box.center,
          _at(track.last),
          reason: 'the pointer stops when the key is released',
        );
      }
    },
  );

  // TEST CASE 2: select dispatches a tap at the pointer position to the WebView.
  testWidgets(
    '2. select taps once per press, at the pointer position in the overlay coordinates',
    (tester) async {
      final controller = _FakeCursorController();
      await _pumpOverlay(tester, _host(controller));
      final start = _pointer(tester).center;

      await _press(tester, LogicalKeyboardKey.select);
      expect(
        controller.taps,
        hasLength(1),
        reason: 'one press of Select makes one tap',
      );
      expect(
        controller.taps.single,
        _at(start),
        reason: 'the first tap is at the centre, where the pointer starts',
      );

      // Hold right for 500 ms. The pointer moves on, and the next tap follows it.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await _pump(tester, const Duration(milliseconds: 500));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      final moved = _pointer(tester).center;
      expect(
        moved.dx,
        greaterThan(start.dx + 10),
        reason: 'the pointer moved right',
      );
      expect(moved.dy, closeTo(start.dy, 0.5));

      await _press(tester, LogicalKeyboardKey.select);
      expect(
        controller.taps,
        hasLength(2),
        reason: 'one more press of Select makes one more tap',
      );
      expect(
        controller.taps[1],
        _at(moved),
        reason: 'the tap is at the pointer position after the move, not at the centre or the start',
      );
    },
  );

  // TEST CASE 3: long press down scrolls the page down.
  testWidgets(
    '3. a long press on down scrolls the page down, and on up scrolls it up; a short press scrolls nothing',
    (tester) async {
      final controller = _FakeCursorController();
      await _pumpOverlay(
        tester,
        _host(controller, longPressDelay: const Duration(milliseconds: 500)),
      );
      final start = _pointer(tester).center;

      // A short press of down (200 ms, under the 500 ms delay) moves the pointer down and scrolls nothing.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await _pump(tester, const Duration(milliseconds: 200));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(_step);
      expect(
        _pointer(tester).center.dy,
        greaterThan(start.dy),
        reason: 'a short press moves the pointer down',
      );
      expect(
        controller.scrolls,
        isEmpty,
        reason: 'a press shorter than the long-press delay does not scroll',
      );

      // Hold down for 1 s. Nothing scrolls in the first 400 ms. After the 500 ms delay the page scrolls down,
      // and it keeps scrolling while the key is held: at least 3 scrolls in the second half of the hold.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      final scrollsAfterFrame = <int>[];
      for (var i = 0; i < 50; i++) {
        await tester.pump(_step);
        scrollsAfterFrame.add(controller.scrolls.length);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      expect(
        scrollsAfterFrame[19],
        0,
        reason: 'no scroll before the 500 ms delay (at 400 ms)',
      );
      expect(
        controller.scrolls,
        isNotEmpty,
        reason: 'a long press scrolls the page',
      );
      expect(
        scrollsAfterFrame[49] - scrollsAfterFrame[24],
        greaterThanOrEqualTo(3),
        reason: 'the page keeps scrolling while the key is held (scrolls from 500 ms to 1 s)',
      );
      expect(
        controller.scrolls.every((dy) => dy > 0),
        isTrue,
        reason:
            'a long press on down scrolls down, with positive amounts: ${controller.scrolls}',
      );

      // The pointer has stopped, and each scroll goes to what is under it.
      expect(controller.scrollPositions.toSet(), {
        tester.getCenter(find.byKey(_pointerKey)) - tester.getTopLeft(find.byType(CursorOverlay)),
      });

      // A long press on up scrolls up, with negative amounts.
      final scrollsBeforeUp = controller.scrolls.length;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await _pump(tester, const Duration(seconds: 1));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      final upScrolls = controller.scrolls.sublist(scrollsBeforeUp);
      expect(
        upScrolls,
        isNotEmpty,
        reason: 'a long press on up scrolls the page',
      );
      expect(
        upScrolls.every((dy) => dy < 0),
        isTrue,
        reason:
            'a long press on up scrolls up, with negative amounts: $upScrolls',
      );
    },
  );

  // TEST CASE 4: the pointer never leaves the visible area.
  testWidgets('4. the pointer never leaves the visible area', (tester) async {
    final controller = _FakeCursorController();
    await _pumpOverlay(
      tester,
      _host(controller, initialSpeed: 200, maxSpeed: 600),
    );
    _expectInside(_pointer(tester));

    // Hold each arrow for 10 s, checking the pointer's box after every frame. A hold that is long enough
    // reaches the edge in its direction (left and right), and the pointer stays on the overlay.
    for (final key in [
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
    ]) {
      await tester.sendKeyDownEvent(key);
      for (final box in await _pump(tester, const Duration(seconds: 10))) {
        _expectInside(box);
      }
      await tester.sendKeyUpEvent(key);
      if (key == LogicalKeyboardKey.arrowRight) {
        expect(
          _pointer(tester).right,
          closeTo(_bounds.right, 1),
          reason: 'a long hold right stops at the right edge',
        );
      }
      if (key == LogicalKeyboardKey.arrowLeft) {
        expect(
          _pointer(tester).left,
          closeTo(_bounds.left, 1),
          reason: 'a long hold left stops at the left edge',
        );
      }
    }
  });

  // Added after the review of HoleBridge-hb5.4.3: DESIGN says "back leaves the browser", and the overlay must
  // work under TvFocusScope, which is how the app runs.
  testWidgets(
    '5. system Back leaves the browser: the route with the overlay pops',
    (tester) async {
      await _pumpPushedOverlay(tester, _FakeCursorController());
      expect(find.byType(CursorOverlay), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(
        find.byType(CursorOverlay),
        findsNothing,
        reason: 'Back closes the page with the overlay',
      );
      expect(find.text('home'), findsOneWidget);
    },
  );

  testWidgets(
    '6. the overlay leaves every other key unhandled, so Back and the rest reach the route',
    (tester) async {
      final controller = _FakeCursorController();
      final unhandled = await _pumpPushedOverlay(tester, controller);

      // The remote's Back arrives as the goBack logical key, which flutter_test cannot send without a
      // deprecated API. Escape and a letter stand for it: the overlay must handle only the four arrows and Select.
      for (final key in [LogicalKeyboardKey.escape, LogicalKeyboardKey.keyA]) {
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyUpEvent(key);
        await tester.pump(_step);
      }

      expect(
        unhandled,
        containsAll([LogicalKeyboardKey.escape, LogicalKeyboardKey.keyA]),
        reason: 'the overlay must not swallow keys it does not use',
      );
      expect(controller.taps, isEmpty);
      expect(controller.scrolls, isEmpty);
    },
  );

  testWidgets(
    '7. under TvFocusScope the arrows and Select stay with the overlay: the focus does not move to the controls around it',
    (tester) async {
      final controller = _FakeCursorController();
      final above = FocusNode(debugLabel: 'above');
      final below = FocusNode(debugLabel: 'below');
      addTearDown(above.dispose);
      addTearDown(below.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => TvFocusScope(child: child!),
          home: Scaffold(
            body: Column(
              children: [
                TextButton(
                  focusNode: above,
                  onPressed: () {},
                  child: const Text('above'),
                ),
                Expanded(
                  child: CursorOverlay(
                    controller: controller,
                    child: const ColoredBox(color: Colors.white),
                  ),
                ),
                TextButton(
                  focusNode: below,
                  onPressed: () {},
                  child: const Text('below'),
                ),
              ],
            ),
          ),
        ),
      );
      final error = tester.takeException();
      if (error != null) throw error;

      for (final key in [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
      ]) {
        final before = _pointer(tester).center;
        await tester.sendKeyDownEvent(key);
        for (var i = 0; i < 10; i++) {
          await tester.pump(_step);
        }
        await tester.sendKeyUpEvent(key);
        await tester.pump(_step);
        final after = _pointer(tester).center;
        expect(
          key == LogicalKeyboardKey.arrowUp
              ? after.dy < before.dy
              : after.dy > before.dy,
          isTrue,
          reason: '$key moves the pointer',
        );
        expect(
          above.hasFocus,
          isFalse,
          reason: '$key must not focus the control above',
        );
        expect(
          below.hasFocus,
          isFalse,
          reason: '$key must not focus the control below',
        );
      }

      await _press(tester, LogicalKeyboardKey.select);
      expect(controller.taps, hasLength(1), reason: 'Select taps');
      expect(above.hasFocus || below.hasFocus, isFalse);
    },
  );

  // Added after the review of HoleBridge-hb5.4.3: gaps in TEST CASES 3 and 4 that a wrong implementation gets through.
  testWidgets(
    '8. the pointer never leaves the visible area vertically: with up and down held for 10 s it reaches the top and bottom edges',
    (tester) async {
      final controller = _FakeCursorController();
      // A long-press delay longer than the hold, so up and down move the pointer for the whole 10 s instead of
      // scrolling after 500 ms (TEST CASE 4 above never gets the pointer to a vertical edge for that reason).
      await _pumpOverlay(
        tester,
        _host(
          controller,
          initialSpeed: 200,
          maxSpeed: 600,
          longPressDelay: const Duration(seconds: 60),
        ),
      );

      for (final key in [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
      ]) {
        await tester.sendKeyDownEvent(key);
        for (final box in await _pump(tester, const Duration(seconds: 10))) {
          _expectInside(box);
        }
        await tester.sendKeyUpEvent(key);
        if (key == LogicalKeyboardKey.arrowUp) {
          expect(
            _pointer(tester).top,
            closeTo(_bounds.top, 1),
            reason: 'a long hold up stops at the top edge',
          );
        } else {
          expect(
            _pointer(tester).bottom,
            closeTo(_bounds.bottom, 1),
            reason: 'a long hold down stops at the bottom edge',
          );
        }
      }
      expect(
        controller.scrolls,
        isEmpty,
        reason: 'nothing scrolls before the delay',
      );
    },
  );

  testWidgets(
    '9. key repeat events add no movement: no frame moves faster than maxSpeed',
    (tester) async {
      await _pumpOverlay(tester, _host(_FakeCursorController()));
      // Hold right for 3 s with a repeat event every 40 ms. The speed is 20 px/s rising to 120 px/s over 1 s.
      final track = await _hold(
        tester,
        LogicalKeyboardKey.arrowRight,
        150,
        repeatEvery: 2,
      );
      for (var i = 1; i < track.length; i++) {
        expect(
          track[i].dx - track[i - 1].dx,
          lessThanOrEqualTo(120 * 0.02 * 1.05),
          reason: 'no frame moves faster than maxSpeed (frame $i)',
        );
      }
      expect(
        track[150].dx - track[125].dx,
        closeTo(60, 3),
        reason: 'after the ramp each 0.5 s moves 60 px',
      );
    },
  );

  testWidgets('10. key repeat events of Select add no taps', (tester) async {
    final controller = _FakeCursorController();
    await _pumpOverlay(tester, _host(controller));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    expect(
      controller.taps,
      hasLength(1),
      reason: 'holding Select is one press: one tap',
    );
  });

  for (final delayMs in [300, 800]) {
    testWidgets(
      '11. with longPressDelay $delayMs ms the page scrolls within 100 ms of the delay and the pointer stops',
      (tester) async {
        final controller = _FakeCursorController();
        await _pumpOverlay(
          tester,
          _host(controller, longPressDelay: Duration(milliseconds: delayMs)),
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
        final scrollsAfterFrame = <int>[];
        final pointerY = <double>[];
        for (var i = 0; i < (delayMs + 700) ~/ 20; i++) {
          await tester.pump(_step);
          scrollsAfterFrame.add(controller.scrolls.length);
          pointerY.add(_pointer(tester).center.dy);
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);

        // scrollsAfterFrame[i] is the count after (i + 1) frames, that is after (i + 1) * 20 ms.
        expect(
          scrollsAfterFrame[(delayMs - 100) ~/ 20 - 1],
          0,
          reason: 'nothing scrolls 100 ms before the delay',
        );
        expect(
          scrollsAfterFrame[(delayMs + 100) ~/ 20 - 1],
          greaterThanOrEqualTo(1),
          reason: 'the page is scrolling 100 ms after the delay',
        );
        expect(
          pointerY.last,
          closeTo(pointerY[(delayMs + 100) ~/ 20 - 1], 0.5),
          reason: 'the pointer stays where it is while the page scrolls',
        );
      },
    );
  }

  // Added after the review of HoleBridge-hb5.4.4: behaviours the code has and the tests above do not pin.
  testWidgets(
    '12. when a dialog takes the focus during a hold, the pointer stops at once and no frame stays scheduled',
    (tester) async {
      await _pumpOverlay(tester, _host(_FakeCursorController()));
      final start = _pointer(tester).center;

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await _pump(tester, const Duration(milliseconds: 100));
      expect(
        _pointer(tester).center.dx,
        greaterThan(start.dx),
        reason: 'the hold moved the pointer before the dialog opened',
      );

      // A dialog (for example a certificate warning) opens over the page. The key-up of the held key now goes
      // to the dialog, never to the overlay, so the overlay has to end the hold itself.
      unawaited(
        showDialog<void>(
          context: tester.element(find.byType(CursorOverlay)),
          builder: (_) => const AlertDialog(title: Text('Certificate')),
        ),
      );
      await tester.pump(_step);
      final stopped = _pointer(tester).center;
      await _pump(tester, const Duration(milliseconds: 500));
      final later = _pointer(tester).center;
      // The key-up goes to the dialog. Send it before the checks, so that a failed check does not leave the
      // key down for the next test.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(_step);
      expect(
        later,
        _at(stopped),
        reason: 'the pointer must not keep moving after the focus left',
      );
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'the ticker must be stopped',
      );
    },
  );

  testWidgets(
    '13. removing the overlay during a hold throws nothing and leaves no running ticker',
    (tester) async {
      await _pumpOverlay(tester, _host(_FakeCursorController()));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await _pump(tester, const Duration(milliseconds: 100));

      // The route is popped while the key is still held (Back pressed together with an arrow). The key-up
      // is sent before the checks, so that a failed check does not leave the key down for the next test.
      await tester.pumpWidget(const SizedBox());
      final unmountError = tester.takeException();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(seconds: 1));
      expect(unmountError, isNull);
      expect(tester.takeException(), isNull);
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: "the overlay's ticker must be disposed",
      );
    },
  );

  testWidgets(
    '14. Enter and numpad Enter tap like Select: once per press, at the pointer',
    (tester) async {
      final controller = _FakeCursorController();
      await _pumpOverlay(tester, _host(controller));
      final start = _pointer(tester).center;

      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
      ]) {
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyRepeatEvent(key);
        await tester.sendKeyUpEvent(key);
      }
      expect(
        controller.taps,
        hasLength(2),
        reason:
            'one tap for Enter and one for numpad Enter, none for the repeats',
      );
      for (final tap in controller.taps) {
        expect(tap, _at(start));
      }
    },
  );

  testWidgets('15. after the key is released no frame stays scheduled', (
    tester,
  ) async {
    await _pumpOverlay(tester, _host(_FakeCursorController()));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await _pump(tester, const Duration(milliseconds: 100));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(_step);
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: 'a stopped hold must not keep the ticker running',
    );
  });
}
