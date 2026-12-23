// Tests of the WebView adapter's main-frame navigation callback (HoleBridge-hb5.8.27): main-frame requests ask
// the browser screen, subframes go on unasked, a throwing screen prevents, and the answer is immediate.
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/webview_navigation.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

const _url = 'https://example.test/a?b=c#d';

void main() {
  test('N1: a main-frame request the screen allows navigates, and the screen gets the url unchanged', () {
    final seen = <String>[];
    final callback = navigationRequestHandler((url) {
      seen.add(url);
      return true;
    });

    final result = callback(const NavigationRequest(url: _url, isMainFrame: true));

    expect(result, NavigationDecision.navigate);
    expect(seen, [_url], reason: 'asked once, with exactly the request url');
  });

  test('N2: a main-frame request the screen refuses is prevented', () {
    final callback = navigationRequestHandler((_) => false);

    expect(callback(const NavigationRequest(url: _url, isMainFrame: true)), NavigationDecision.prevent);
  });

  test('N3: a subframe navigates without asking the screen', () {
    var calls = 0;
    final callback = navigationRequestHandler((_) {
      calls++;
      return false;
    });

    final result = callback(const NavigationRequest(url: _url, isMainFrame: false));

    expect(result, NavigationDecision.navigate);
    expect(calls, 0, reason: 'subframes are not mapped, so the screen is not asked');
  });

  test('N4: a screen that throws prevents the navigation, and nothing escapes', () {
    final callback = navigationRequestHandler((_) => throw StateError('the screen could not judge it'));
    const request = NavigationRequest(url: _url, isMainFrame: true);

    expect(() => callback(request), returnsNormally);
    expect(callback(request), NavigationDecision.prevent);
  });

  test('N5: the answer is immediate, not a Future', () {
    for (final allow in [true, false]) {
      final result = navigationRequestHandler((_) => allow)(const NavigationRequest(url: _url, isMainFrame: true));

      expect(result, isA<NavigationDecision>(), reason: 'allow $allow');
      expect(result is Future, isFalse, reason: 'allow $allow');
    }
  });

  test('N6: two calls give independent answers: the handler holds no state', () {
    final answers = [true, false];
    var i = 0;
    final callback = navigationRequestHandler((_) => answers[i++]);
    const request = NavigationRequest(url: _url, isMainFrame: true);

    expect(callback(request), NavigationDecision.navigate);
    expect(callback(request), NavigationDecision.prevent);
  });
}
