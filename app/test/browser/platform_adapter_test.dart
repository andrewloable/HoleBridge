import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/browser/browser_mode.dart';
import 'package:holebridge/src/browser/platform_adapter.dart';
import 'package:holebridge/src/browser/profiles.dart';

PlatformCaps _caps(
  TargetPlatform platform, {
  bool isTv = false,
  bool webView = false,
  bool storage = false,
}) => platformCaps(
  platform: platform,
  isTv: isTv,
  webViewAvailable: webView,
  perServiceStorage: storage,
);

void main() {
  group('platformCaps', () {
    test('Linux desktop has no WebView, whatever the inputs say', () {
      final caps = _caps(TargetPlatform.linux, webView: true, storage: true);

      expect(caps.hasWebView, isFalse);
      expect(caps.perServiceStorage, isFalse);
      expect(caps.isLinuxDesktop, isTrue);
      expect(caps.isTv, isFalse);
      expect(modeFor(caps), BrowserMode.system);
    });

    test('Android phone: WebView with storage gives separate', () {
      expect(
        modeFor(_caps(TargetPlatform.android, webView: true, storage: true)),
        BrowserMode.separate,
      );
    });

    test('Android phone: WebView without storage gives shared', () {
      expect(
        modeFor(_caps(TargetPlatform.android, webView: true)),
        BrowserMode.shared,
      );
    });

    test('Android phone: no WebView gives system', () {
      expect(modeFor(_caps(TargetPlatform.android)), BrowserMode.system);
    });

    test('Android TV: no WebView gives addressOnly', () {
      final caps = _caps(TargetPlatform.android, isTv: true);

      expect(caps.isTv, isTrue);
      expect(modeFor(caps), BrowserMode.addressOnly);
    });

    test('Android TV: WebView with storage gives separate', () {
      expect(
        modeFor(
          _caps(
            TargetPlatform.android,
            isTv: true,
            webView: true,
            storage: true,
          ),
        ),
        BrowserMode.separate,
      );
    });

    test('iOS and macOS with a WebView and storage give separate', () {
      expect(
        modeFor(_caps(TargetPlatform.iOS, webView: true, storage: true)),
        BrowserMode.separate,
      );
      expect(
        modeFor(_caps(TargetPlatform.macOS, webView: true, storage: true)),
        BrowserMode.separate,
      );
    });

    test('Windows without a WebView2 runtime gives system', () {
      expect(modeFor(_caps(TargetPlatform.windows)), BrowserMode.system);
    });

    test('Windows with a WebView2 runtime and storage gives separate', () {
      expect(
        modeFor(_caps(TargetPlatform.windows, webView: true, storage: true)),
        BrowserMode.separate,
      );
    });

    test(
      'isTv is ignored on iOS: no WebView gives system, not addressOnly',
      () {
        final caps = _caps(TargetPlatform.iOS, isTv: true);

        expect(caps.isTv, isFalse);
        expect(modeFor(caps), BrowserMode.system);
      },
    );

    test('isTv is ignored on macOS and Windows too', () {
      for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
        expect(_caps(platform, isTv: true).isTv, isFalse, reason: '$platform');
      }
    });

    test('perServiceStorage without a WebView is reported as false', () {
      final caps = _caps(TargetPlatform.android, storage: true);

      expect(caps.hasWebView, isFalse);
      expect(caps.perServiceStorage, isFalse);
    });

    test('Fuchsia gives system, whatever the inputs say', () {
      final caps = _caps(TargetPlatform.fuchsia, webView: true, storage: true);

      expect(caps.hasWebView, isFalse);
      expect(caps.perServiceStorage, isFalse);
      expect(caps.isLinuxDesktop, isFalse);
      expect(caps.isTv, isFalse);
      expect(modeFor(caps), BrowserMode.system);
    });
  });

  group('storeProfileName', () {
    test('is the hb- prefix and the first 32 hex characters of SHA-256', () {
      expect(
        storeProfileName('2:h1/web'),
        'hb-5eaa3c5c77972660cd4eae057ad113bd',
      );
      expect(
        storeProfileName('2:h1/jellyfin'),
        'hb-573760f43aea316e99ff003ddcbe6240',
      );
    });

    test('is the same every time for the same store id', () {
      expect(storeProfileName('2:h1/web'), storeProfileName('2:h1/web'));
    });

    test('matches the platform-safe pattern', () {
      expect(
        storeProfileName('2:h1/web'),
        matches(RegExp(r'^hb-[0-9a-f]{32}$')),
      );
    });
  });

  group('storeUuid', () {
    test('sets the version and variant bits of the first 16 SHA-256 bytes', () {
      expect(storeUuid('2:h1/web'), '5eaa3c5c-7797-5660-8d4e-ae057ad113bd');
      expect(
        storeUuid('2:h1/jellyfin'),
        '573760f4-3aea-516e-99ff-003ddcbe6240',
      );
    });

    test('is a well-formed UUID with version 5 and the RFC 4122 variant', () {
      expect(
        storeUuid('2:h1/web'),
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
    });
  });

  test('neither name contains the host id or the service name', () {
    const hostId = '0123456789abcdef0123456789abcdef';
    final storeId = '${hostId.length}:$hostId/web';

    final name = storeProfileName(storeId);
    final uuid = storeUuid(storeId);

    for (final derived in [name, uuid]) {
      expect(derived, isNot(contains(hostId)));
      expect(derived, isNot(contains('web')));
      expect(derived, isNot(contains(storeId)));
    }
  });

  test('PlatformProfiles gives different names for pairs that differ only by a slash', () async {
    final profiles = PlatformProfiles((id) async => storeProfileName(id));

    final ab = await profiles.profileFor('a/b', 'c');
    final a = await profiles.profileFor('a', 'b/c');

    expect(ab, isNot(equals(a)));
    expect(await profiles.profileFor('a/b', 'c'), equals(ab));
  });
}
