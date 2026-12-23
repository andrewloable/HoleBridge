# holebridge

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## Android release builds

Build the release APK with the Flutter tool, not with `./gradlew assembleRelease` on its own:

```sh
cd app
flutter build apk --release
```

Flutter rewrites `android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java` on
each build. A release build leaves out the dev-only plugin `integration_test`, so the file compiles.
`flutter pub get` rewrites it with that plugin included, and a raw `./gradlew assembleRelease` run
after that fails with "package dev.flutter.plugins.integration_test does not exist" until
`flutter build apk --release` runs again. `./gradlew assembleDebug` is not affected.

R8 keeps the VPN JNI binding `app.holebridge.holebridge.vpn.TunNative` and its native methods, as
set in `android/app/proguard-rules.pro`. The native library looks them up by name.

## VPN mode end to end (Android emulator)

```sh
cd app
tool/run_vpn_e2e.sh
```

The script starts a HyperDHT testnet on this machine's LAN address (`tool/vpn_e2e_testnet.js`), an HTTP
test target, and `holebridge host` built from this repository, sharing the target as `web`. It then builds
`integration_test/vpn_mode_test.dart` as the app (`flutter build apk -t`), installs and starts it on the
running emulator, or on the first AVD (or `HOLEBRIDGE_AVD`), which it boots. The test adds the host by link
and turns VPN mode on, and the script reads its result from logcat. It does not use `flutter test`, whose
device discovery also asks Xcode and can hang on a Mac. With the app in the background,
the script fetches `http://web.host.internal/` and looks up `example.com` from the emulator's shell.
It stops everything it started. It needs `go`, `node`, `python3`, the Android SDK, and `npm ci` in
`app/engine`. Set `HOLEBRIDGE_E2E_ADDRESS` when this machine's first LAN address is not the one the
emulator reaches.

The app reaches the testnet through a debug-only seam. A debug build made with
`--dart-define=HOLEBRIDGE_TEST_BOOTSTRAP=<host:port,...>` sends the engine a `testnet` request
([spec/ipc.md](../spec/ipc.md)) at each engine start. A release build never sends it.
