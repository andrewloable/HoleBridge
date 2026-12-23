// Tests of the WebView adapter's store profiles and platform probes (HoleBridge-hb5.8.35).
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/browser_mode.dart';
import 'package:holebridge/src/browser/platform_adapter.dart';
import 'package:holebridge/src/browser/profiles.dart';
import 'package:holebridge/src/browser/webview_profile.dart';
import 'package:holebridge/src/browser/webview_shim.dart';

/// A shim that counts its calls and answers [available] and [multiProfile], or throws when told to.
class FakeShim implements WebViewShim {
  FakeShim({this.available = true, this.multiProfile = true, this.availableThrows = false, this.multiThrows = false});

  final bool available;
  final bool multiProfile;
  final bool availableThrows;
  final bool multiThrows;
  int availableCalls = 0;
  int multiCalls = 0;
  int otherCalls = 0;

  int get calls => availableCalls + multiCalls + otherCalls;

  @override
  Future<bool> isWebViewAvailable() async {
    availableCalls++;
    if (availableThrows) throw StateError('no provider');
    return available;
  }

  @override
  Future<bool> isMultiProfileSupported() async {
    multiCalls++;
    if (multiThrows) throw StateError('no feature');
    return multiProfile;
  }

  @override
  Future<void> setProfile(int webViewId, String profileName) async => otherCalls++;

  @override
  Future<bool> deleteProfile(String profileName) async {
    otherCalls++;
    return true;
  }

  @override
  Future<void> tap(int webViewId, double x, double y) async => otherCalls++;

  @override
  Future<void> wheel(int webViewId, double x, double y, double dy) async => otherCalls++;
}

const _otherPlatforms = [TargetPlatform.windows, TargetPlatform.linux, TargetPlatform.fuchsia];
const _darwin = [TargetPlatform.iOS, TargetPlatform.macOS];

Matcher _probe(bool webViewAvailable, bool perServiceStorage) => isA<WebViewProbe>()
    .having((p) => p.webViewAvailable, 'webViewAvailable', webViewAvailable)
    .having((p) => p.perServiceStorage, 'perServiceStorage', perServiceStorage);

Future<WebViewProbe> _darwinProbe(TargetPlatform platform, String? version, {bool? supported}) => supported == null
    ? probeWebView(platform: platform, shim: FakeShim(), operatingSystemVersion: version)
    : probeWebView(platform: platform, shim: FakeShim(), operatingSystemVersion: version, darwinStoreSupported: supported);

BrowserMode _mode(TargetPlatform platform, WebViewProbe probe, {bool isTv = false}) => modeFor(
  platformCaps(
    platform: platform,
    isTv: isTv,
    webViewAvailable: probe.webViewAvailable,
    perServiceStorage: probe.perServiceStorage,
  ),
);

void main() {
  group('openStoreProfile', () {
    test('P1: Android gets the profile name', () async {
      expect(await openStoreProfile('2:h1/web', platform: TargetPlatform.android), 'hb-5eaa3c5c77972660cd4eae057ad113bd');
    });

    test('P2: iOS and macOS get the store UUID', () async {
      for (final platform in _darwin) {
        expect(
          await openStoreProfile('2:h1/web', platform: platform),
          '5eaa3c5c-7797-5660-8d4e-ae057ad113bd',
          reason: '$platform',
        );
      }
    });

    test('P3: other platforms never get a store', () async {
      for (final platform in _otherPlatforms) {
        await expectLater(openStoreProfile('2:h1/web', platform: platform), throwsUnsupportedError, reason: '$platform');
      }
    });

    test('P4: through PlatformProfiles, pairs stay apart and names reveal nothing', () async {
      final profiles = PlatformProfiles((id) => openStoreProfile(id, platform: TargetPlatform.android));

      expect(await profiles.profileFor('a/b', 'c'), isNot(await profiles.profileFor('a', 'b/c')));
      expect(await profiles.profileFor('a', 'b'), await profiles.profileFor('a', 'b'));
      const hostId = '0123456789abcdef0123456789abcdef';
      final name = await profiles.profileFor(hostId, 'web') as String;
      expect(name, isNot(contains(hostId)));
      expect(name, isNot(contains('web')));
    });
  });

  group('probeWebView', () {
    test('Q1: Android with a WebView and profiles', () async {
      expect(await probeWebView(platform: TargetPlatform.android, shim: FakeShim()), _probe(true, true));
    });

    test('Q2: Android with a WebView but no profiles', () async {
      expect(
        await probeWebView(platform: TargetPlatform.android, shim: FakeShim(multiProfile: false)),
        _probe(true, false),
      );
    });

    test('Q3: Android without a WebView does not ask about profiles', () async {
      final shim = FakeShim(available: false);

      expect(await probeWebView(platform: TargetPlatform.android, shim: shim), _probe(false, false));
      expect(shim.multiCalls, 0);
    });

    test('Q4: a shim error counts as false', () async {
      expect(
        await probeWebView(platform: TargetPlatform.android, shim: FakeShim(availableThrows: true)),
        _probe(false, false),
      );
      expect(
        await probeWebView(platform: TargetPlatform.android, shim: FakeShim(multiThrows: true)),
        _probe(true, false),
      );
    });

    test('Q5: iOS needs 17 or later', () async {
      const ios = TargetPlatform.iOS;
      expect(await _darwinProbe(ios, 'Version 17.4.1 (Build 21E236)', supported: true), _probe(true, true));
      expect(await _darwinProbe(ios, 'Version 16.7.2 (Build 20H115)', supported: true), _probe(true, false));
      for (final version in [null, '', 'garbage']) {
        expect(await _darwinProbe(ios, version, supported: true), _probe(true, false), reason: 'version $version');
      }
      expect(await _darwinProbe(ios, '17', supported: true), _probe(true, true));
    });

    test('Q6: macOS needs 14 or later', () async {
      const macos = TargetPlatform.macOS;
      expect(await _darwinProbe(macos, 'Version 14.4.1 (Build 23E224)', supported: true), _probe(true, true));
      expect(await _darwinProbe(macos, 'Version 13.6.1 (Build 22G313)', supported: true), _probe(true, false));
    });

    test('Q7: without the Darwin data store patch iOS stays shared', () async {
      expect(await _darwinProbe(TargetPlatform.iOS, 'Version 17.4.1 (Build 21E236)'), _probe(true, false));
    });

    test('Q7: the Darwin data store patch has not landed', () {
      expect(darwinPerServiceStorage, isFalse);
    });

    test('Q8: other platforms have nothing and ask nothing', () async {
      for (final platform in _otherPlatforms) {
        final shim = FakeShim();
        expect(await probeWebView(platform: platform, shim: shim), _probe(false, false), reason: '$platform');
        expect(shim.calls, 0, reason: '$platform');
      }
    });

    test('Q9: iOS and macOS do not ask the shim', () async {
      for (final platform in _darwin) {
        final shim = FakeShim();
        await probeWebView(platform: platform, shim: shim, operatingSystemVersion: 'Version 17.4.1 (Build 21E236)');
        expect(shim.calls, 0, reason: '$platform');
      }
    });
  });

  test('Q10: the probes pick the expected browser modes', () async {
    const android = TargetPlatform.android;
    final q1 = await probeWebView(platform: android, shim: FakeShim());
    final q2 = await probeWebView(platform: android, shim: FakeShim(multiProfile: false));
    final q3 = await probeWebView(platform: android, shim: FakeShim(available: false));
    expect(_mode(android, q1, isTv: true), BrowserMode.separate);
    expect(_mode(android, q2, isTv: true), BrowserMode.shared);
    expect(_mode(android, q3, isTv: true), BrowserMode.addressOnly);

    final ios = await _darwinProbe(TargetPlatform.iOS, 'Version 17.4.1 (Build 21E236)');
    expect(_mode(TargetPlatform.iOS, ios), BrowserMode.shared);
    for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
      expect(_mode(platform, await probeWebView(platform: platform, shim: FakeShim())), BrowserMode.system);
    }
  });
}
