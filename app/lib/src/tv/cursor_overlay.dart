// The D-pad cursor over the in-app browser on Android TV (docs/architecture.md#the-in-app-browser,
// docs/decisions.md D24). The remote's arrows move a pointer over the page, Select taps at the pointer,
// and a long press on up or down scrolls the page.
import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// What the cursor does to the page. The in-app browser's WebView adapter implements it (the real adapter
/// waits for the owner decision in HoleBridge-hb5.8.22); the tests implement it as a fake that records
/// the calls.
abstract interface class CursorController {
  /// Dispatches a tap at [position]. The position is in the overlay's local coordinates. The overlay covers
  /// the WebView exactly, so these are also the WebView's own coordinates.
  Future<void> tap(Offset position);

  /// Scrolls what is at [position] (as in [tap]) by [dy] logical pixels: the page, or a scrolling panel in it. A
  /// positive [dy] scrolls down, a negative one scrolls up.
  Future<void> scroll(double dy, Offset position);
}

/// A pointer over [child] (the WebView), driven by the remote's keys through [controller].
///
/// - The arrows move the pointer. It starts at the centre of the overlay, and a press starts it moving at
///   once. While a key is held, the speed starts at [initialSpeed] logical pixels per second, rises in a
///   straight line to [maxSpeed] over [rampDuration], and then stays at [maxSpeed]. Releasing the key stops it.
/// - The pointer's whole box stays inside the overlay: it stops at the overlay's edges.
/// - Select (or Enter) taps once per press: controller.tap is called with the pointer's centre.
/// - Up and down move the pointer like the other arrows until the hold has lasted [longPressDelay]. From then
///   on the pointer stops and the page scrolls instead: down for down, up for up, for as long as the key is
///   held, at a fixed 600 logical pixels per second. A press shorter than [longPressDelay] scrolls nothing.
/// - Any other key, Back included, is left to the route, so Back leaves the browser as usual.
///
/// The overlay takes the key focus when it is shown. The pointer's box is keyed ValueKey('cursor-pointer'),
/// so that tests can find it.
class CursorOverlay extends StatefulWidget {
  const CursorOverlay({
    required this.controller,
    required this.child,
    this.initialSpeed = 200,
    this.maxSpeed = 1200,
    this.rampDuration = const Duration(milliseconds: 1500),
    this.longPressDelay = const Duration(milliseconds: 500),
    super.key,
  });

  /// Receives the taps and scrolls.
  final CursorController controller;

  /// The page the pointer moves over: the WebView (BrowserWebView.build).
  final Widget child;

  /// The pointer's speed, in logical pixels per second, on the first frame of a hold.
  final double initialSpeed;

  /// The fastest the pointer moves, in logical pixels per second.
  final double maxSpeed;

  /// How long a hold takes to reach [maxSpeed].
  final Duration rampDuration;

  /// How long an up or down hold lasts before the page scrolls instead of the pointer moving.
  final Duration longPressDelay;

  @override
  State<CursorOverlay> createState() => _CursorOverlayState();
}

/// The pointer's radius in logical pixels. Its box is twice this across.
const double _pointerRadius = 12;

/// How fast the page scrolls during a long press, in logical pixels per second.
const double _scrollSpeed = 600;

/// The arrow keys, with the direction each one moves the pointer. Up and down also scroll the page on a long
/// press.
final Map<LogicalKeyboardKey, Offset> _arrows = {
  LogicalKeyboardKey.arrowLeft: Offset(-1, 0),
  LogicalKeyboardKey.arrowRight: Offset(1, 0),
  LogicalKeyboardKey.arrowUp: Offset(0, -1),
  LogicalKeyboardKey.arrowDown: Offset(0, 1),
};

/// The keys that tap: the remote's OK (select), and Enter, which Flutter's Activate intent also takes.
final Set<LogicalKeyboardKey> _selectKeys = {
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
};

/// The pointer's box, which the tests find by this key.
const _pointerKey = ValueKey<String>('cursor-pointer');

/// [value] limited to the range from [low] to [high]. Unlike num.clamp, it does not throw when the range is
/// empty, which happens when the overlay is smaller than the pointer.
double _within(double value, double low, double high) =>
    value < low ? low : (value > high ? high : value);

/// The state of [CursorOverlay]: the pointer's position, the held key and the timing of the hold.
class _CursorOverlayState extends State<CursorOverlay>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);

  /// The arrow that is held, or null. Only one arrow moves the pointer at a time: the one pressed last.
  LogicalKeyboardKey? _heldKey;

  /// How long [_heldKey] has been down, counted in frame time (not the real clock).
  Duration _held = Duration.zero;

  /// The frame time of the last tick of this hold, or null before the first tick.
  Duration? _lastTick;

  /// The pointer's centre in overlay coordinates. Null until the pointer first moves: until then it is in the
  /// middle of the overlay.
  Offset? _pointer;

  /// The overlay's size at the last layout.
  Size _size = Size.zero;

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  /// The pointer's centre, kept inside the overlay.
  Offset get _centre => _clamp(_pointer ?? _size.center(Offset.zero));

  /// [centre] moved, if needed, so that the pointer's whole box stays inside the overlay.
  Offset _clamp(Offset centre) => Offset(
    _within(centre.dx, _pointerRadius, _size.width - _pointerRadius),
    _within(centre.dy, _pointerRadius, _size.height - _pointerRadius),
  );

  /// The pointer's speed after [held] of a hold: a straight line from initialSpeed to maxSpeed over
  /// rampDuration, and then maxSpeed.
  double _speedAt(Duration held) {
    final ramp = widget.rampDuration.inMicroseconds;
    final t = ramp <= 0 ? 1.0 : _within(held.inMicroseconds / ramp, 0, 1);
    return widget.initialSpeed + (widget.maxSpeed - widget.initialSpeed) * t;
  }

  KeyEventResult _onKeyEvent(KeyEvent event) {
    final key = event.logicalKey;
    if (_selectKeys.contains(key)) {
      // One tap per press: the repeat events of a held key tap nothing.
      if (event is KeyDownEvent) unawaited(widget.controller.tap(_centre));
      return KeyEventResult.handled;
    }
    if (!_arrows.containsKey(key)) return KeyEventResult.ignored;
    // The arrows are always handled, so that TvFocusScope does not move the focus off the overlay. A repeat
    // event moves nothing: the frames move the pointer.
    if (event is KeyDownEvent && key != _heldKey) {
      _startHold(key);
    } else if (event is KeyUpEvent && key == _heldKey) {
      _stopHold();
    }
    return KeyEventResult.handled;
  }

  void _startHold(LogicalKeyboardKey key) {
    _heldKey = key;
    _held = Duration.zero;
    _lastTick = null;
    _ticker.stop(); // A hold that replaces another one restarts the ticker.
    _ticker.start();
  }

  /// Ends the hold, so the pointer and the scroll stop at once.
  void _stopHold() {
    _heldKey = null;
    _ticker.stop();
  }

  void _onTick(Duration elapsed) {
    final key = _heldKey;
    if (key == null) return;
    final dt = elapsed - (_lastTick ?? elapsed);
    _lastTick = elapsed;
    final heldBefore = _held;
    _held += dt;
    final seconds = dt.inMicroseconds / Duration.microsecondsPerSecond;
    final direction = _arrows[key]!;

    if (direction.dy != 0 && _held >= widget.longPressDelay) {
      // A long press on up or down: the page scrolls, and the pointer stays where it is.
      final dy = direction.dy * _scrollSpeed * seconds;
      if (dy != 0) unawaited(widget.controller.scroll(dy, _centre));
      return;
    }

    // The speed rises through the frame, so the distance uses its average over the frame.
    final speed = (_speedAt(heldBefore) + _speedAt(_held)) / 2;
    final next = _clamp(_centre + direction * (speed * seconds));
    setState(() => _pointer = next);
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      // If the focus leaves while a key is held, its key-up never reaches here: stop the hold rather than let
      // the pointer run on.
      onFocusChange: (hasFocus) {
        if (!hasFocus) _stopHold();
      },
      onKeyEvent: (_, event) => _onKeyEvent(event),
      child: LayoutBuilder(
        builder: (context, constraints) {
          _size = constraints.biggest;
          final centre = _centre;
          return Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              Positioned(
                left: centre.dx - _pointerRadius,
                top: centre.dy - _pointerRadius,
                width: 2 * _pointerRadius,
                height: 2 * _pointerRadius,
                child: IgnorePointer(
                  child: DecoratedBox(
                    key: _pointerKey,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0x66000000),
                      border: Border.all(
                        color: const Color(0xFFFFFFFF),
                        width: 2,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
