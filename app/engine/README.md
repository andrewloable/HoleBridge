# App engine

HoleBridge's app role: the engine the Flutter app runs in a Bare worklet, started with
`BareWorklet.start(bundlePath:)` from flutter_pear_bare. The engine code is ours. Its Holepunch
dependencies are pinned exactly in `package.json` and `package-lock.json`.

## Run the tests

```sh
npm ci
npm run check-pins   # fails on any dependency that is not an exact x.y.z version
npm test             # runs test/all.js under the Bare runtime, then test/desktop-stdio.js under node
```

Add each new `*.test.js` file to `test/all.js`.

## Build the bundle

```sh
npm run bundle
```

This writes `dist/engine.bundle` from `index.js`, and the native addons it loads under
`dist/node_modules`, because `bare-pack --offload-addons` puts them on disk. `dist/` is git-ignored.
`tool/copy_engine_bundle.sh` runs this, copies the bundle and the addons into the Flutter assets, and packs the bundle
for Android and iOS, with its native addons as libraries: `app/android/app/src/main/jniLibs/`, and on a Mac
`app/ios/EngineAddons/`, which `tool/embed_ios_addons.sh` puts into the iOS app while Xcode builds it.

## Stdout stays clean

`index.js` sends `console.log`, `console.info` and `console.debug` to stderr before anything else
loads. On desktop, stdout carries the IPC frames, so one stray log line would corrupt them.

Frames cross the channel as a 4-byte big-endian length and then the frame bytes. On mobile the
channel is `BareKit.IPC`. Desktop has no `BareKit`, so `index.js` uses this process's own stdin and
stdout through `bare-pipe`. `test/desktop-stdio.js` runs the engine that way and checks its replies:
stdout carries exactly one frame per frame the engine is sent that it answers, and nothing else. When stdin
ends, the app is gone, so the engine exits; otherwise a crashed app would leave its tunnel open.

## Native addons

The bundle loads native addons: `bare-pipe` for the channel, and through the engine modules
`udx-native`, `sodium-native` (through `sodium-universal`) and `bare-tcp`.

**Desktop.** The bundle loads each addon from disk, next to itself. The copy script puts each addon in
`app/assets/engine_addons/`, and `EngineHost` writes it back beside the bundle copy. The copies are
for the build host only, so this works for macOS arm64 (checked by the desktop smoke test).

**Android.** Bare loads an addon as a library linked into the app. So the copy script also packs
`app/assets/engine_mobile.bundle` (`bare-pack --linked`), which names the libraries, and `bare-link`
writes them to `app/android/app/src/main/jniLibs/`, one per ABI (arm64-v8a, armeabi-v7a, x86_64).
Both are git-ignored. Their names carry the versions, so they sit beside the ones flutter_pear_bare
ships. `EngineHost` starts this bundle on Android and iOS and writes no addon file there.
This needs flutter_pear_bare 0.4.16 or newer: older releases ignore `bundlePath` on mobile.

**iOS.** `EngineHost` starts the same bundle. Its addons are xcframeworks in `app/ios/EngineAddons/`
(git-ignored), which `tool/embed_ios_addons.sh` puts into the app's Frameworks folder during the Xcode build.
