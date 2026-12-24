# Changelog

All notable changes to HoleBridge are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Releases are made by a person publishing a release on GitHub for a `v<version>` tag. A draft does not count:
publish it. Publishing starts the release workflow (`.github/workflows/release.yml`), which builds the archives
and uploads them to that release. If the changelog has a `## [<version>]` section for the version, the section
replaces the notes written on GitHub; if it has none, the notes written on GitHub stay. Add the section in the
commit that the tag points at.

The apps are built by a second workflow (`.github/workflows/app-release.yml`): Android, and installers for macOS,
Windows and Linux. Each half is off until its repository variable is `true` (`ANDROID_RELEASE`,
`DESKTOP_RELEASE`). Its header lists the signing secrets, and the tag must be the version in `app/pubspec.yaml`.

## [Unreleased]

## [1.0.0-rc.1]

A test release, to check how releases are built and installed. It will be removed again. Please wait for 1.0.0.

## [1.0.0]

The first release. HoleBridge lets you reach the services on your home server from your TV, phone or computer, without
opening a port, without an account and without a central server.

### The host, on your server

- One program for Linux, macOS and Windows, on amd64 and arm64, and a Docker image for Linux.
- Share many services under their own names, over TCP and UDP. You can add or remove one while the host runs.
- `holebridge share 8080` shares one port for as long as the command runs, with a key that ends with it.
- Runs at boot with systemd, launchd or as a Windows service.

### The app

- For Android phones, Android TV and Google TV, macOS (Apple silicon), Windows (x64) and Linux (x64).
- Add a server by scanning its QR code, pasting its link or typing its key. A TV takes it from your phone.
- The app connects over your own network when it can, and otherwise directly over the internet, encrypted from end
  to end.
- Web services open in the app's own browser. On Windows and Linux they open in your normal browser.
- Other apps can use your services too. On a computer they connect to a local address. On Android, VPN mode gives every
  service a name, such as `jellyfin.living-room.internal`, that works in every app, even with HoleBridge closed.

### Who gets in

- The QR code and the link carry a long secret next to the 9-character key. Treat them like a password.
- A scoped key opens only the services you name, for example for a friend. It can end by itself after a time you set.
- A PIN keeps a leaked link from opening anything.
- The app remembers your server and warns you when a different one answers in its place.
- `holebridge key --rotate --strong` makes an 18-character key.

### Known limits

- Some networks give every connection a new port. If both your home line and the network you are on do that, the app
  cannot connect from there. This can happen with mobile data and a home line that shares its public address with other
  customers. Try another network.
- The iPhone and iPad app is not part of this release.
- On Windows, Linux and macOS, and on older Android devices, web services share one set of logins. Signing in to one can
  sign you out of another. The app warns you.
- The Windows installer is not signed yet, so Windows shows a warning before it runs.
- The host and the app must speak the same protocol version. If the app reports `HB-VERSION-MISMATCH`, update the older
  side.
