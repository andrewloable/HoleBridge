# Using other apps through HoleBridge

HoleBridge is not only for its own browser. Jellyfin's app, an SSH client, a database tool or a game can
use a host's services too. This page explains how, on each kind of device. The app's screens are in
[cli.md, the app](cli.md#the-app).

## How another app reaches a service

Once the HoleBridge app has connected a host, each of the host's services has an address on your device:

- **Without VPN mode:** `127.0.0.1:<port>`, a local port the HoleBridge app listens on. Anything you
  point at that address goes through the tunnel to the service on the host.
- **With VPN mode** (Android now, iPhone later): a name, `<service>.<host>.internal`, such as
  `jellyfin.living-room.internal`. Any app on the device can use it ([VPN mode](#android-phone-with-vpn-mode)).

The host's screen shows these addresses. Two buttons copy them:

- **Use the native app**, on a web service (`https` or `http`), copies the address to paste into the
  service's own app, such as Jellyfin's.
- **Copy address**, on a `tcp`, `udp` or `unknown` service, copies the address to paste into an SSH
  client, a database tool or a game.

Both copy `127.0.0.1:<port>`, or the service's name with VPN mode on. The copied text has no scheme:
add `https://` or `http://` where the other app asks for a URL.

### Ports that stay the same

Without VPN mode, the app first tries the service's own port, the one it has on the host. If that port is
taken on your device, or the system does not allow it, the system picks a free one. Either way the app
**remembers the port per host and service**, so an address you saved in another app keeps working the next
time.

To choose a port yourself, long-press the service's tile (with a TV remote, press Select on the service's
name), type a port from 1 to 65535 and tap **Save**. The app then connects the host again to use it.

### The session wakes on demand

The tunnel opens when something uses it. Connecting to a service's address wakes the host's session, so
the other app may wait a moment on its first connection while HoleBridge finds the host
([sessions](architecture.md#sessions-and-reconnects)).

## Desktop (macOS, Windows, Linux)

Install the app from the release's files:

- **macOS** (Apple silicon): open the `.dmg` and drag HoleBridge to Applications.
- **Windows** (x64): run the `.msi`. It is not signed yet, so Windows warns first: choose **More info**, then
  **Run anyway**.
- **Linux** (x64, Debian and Ubuntu): `sudo apt install ./holebridge-app-<version>-linux-amd64.deb`. The app
  keeps host keys in the desktop's password store (GNOME Keyring or KWallet) and does not start without one.

The HoleBridge app must be running for its local ports to answer. It keeps them open while its window is
in the background, and after you close the window: HoleBridge then stays in the tray, or in the menu bar on a
Mac ([cli.md, the app](cli.md#the-app)). **Quit** in the tray closes the addresses.

Examples:

- **SSH:** for a service `ssh` at `127.0.0.1:53817`, run `ssh -p 53817 user@127.0.0.1`.
- **A database tool:** host `127.0.0.1`, port as copied.
- **Jellyfin's desktop app or another browser:** `http://127.0.0.1:8096`, with the port as copied.

The addresses are on `127.0.0.1`, so only this computer can use them. To let other devices on your network
use them too, turn on **Share with my network** for that host in Settings. The app then listens on all of
the computer's addresses and shows a warning: anyone on that network can then reach those services.

## Android phone without VPN mode

Without VPN mode, HoleBridge pauses its tunnel when it goes to the background, and resumes when you come
back: its `127.0.0.1` ports exist only while HoleBridge is open. So another app on the phone, which puts
HoleBridge in the background as soon as you switch to it, cannot use them. That leaves:

- web services, through **Open** in HoleBridge's own browser;
- other devices on your network, with **Share with my network** for that host, while HoleBridge stays
  open on the phone.

For native apps on the phone, turn on VPN mode.

## Android phone with VPN mode

Turn on **VPN mode** in Settings. Android asks once for its VPN approval. If you decline, VPN mode stays
off and Settings says the approval is needed.

With VPN mode on:

- Every app on the phone reaches each service by its name, `jellyfin.living-room.internal`, even with
  HoleBridge closed. Any port on that name reaches the service.
- **Use the native app** and **Copy address** copy the name. **Open** still shows the service in HoleBridge's
  own browser, which does not need the name.
- Only these names go through HoleBridge. All other traffic leaves the phone as usual, and nothing is sent
  while no app uses a service.
- VPN mode takes the phone's one VPN slot: another VPN app cannot run at the same time.

Details: [architecture.md, VPN mode](architecture.md#vpn-mode-android-and-ios).

## Android TV and Google TV

A TV is where native apps matter most: Jellyfin's TV app plays video far better than any browser.

1. Add the host from your phone with **Add from phone** ([cli.md, the app](cli.md#the-app)).
2. Turn on **VPN mode** in Settings, so TV apps that run on their own, such as Jellyfin's, reach the
   service by name: `jellyfin.living-room.internal`.
3. On the service's tile, **Use the native app** shows the address to type into the TV app.

Without VPN mode, HoleBridge pauses its tunnel in the background, as on a phone, so a TV app cannot use
`127.0.0.1:<port>`.

Web services open in HoleBridge's own browser with a pointer you move with the remote's arrows; Select
taps, and a long press on up or down scrolls. A TV with no usable browser shows the service's address
instead.

## iPhone and iPad

iOS stops the network of an app that is in the background. So, until VPN mode comes to iOS:

- The tunnel works only while HoleBridge is on screen. Another app on the iPhone cannot use
  `127.0.0.1:<port>` while HoleBridge is in the background.
- Web services work well, because they open in HoleBridge's own browser, which keeps HoleBridge on
  screen.
- Native apps that need a service, such as Jellyfin's, have to wait for VPN mode on iOS (planned, see the
  [roadmap](roadmap.md)). It will give the same names as on Android.

## Which address to use

| Device | Web service in a native app | SSH, database, game |
|---|---|---|
| Desktop | `127.0.0.1:<port>` while the app runs | `127.0.0.1:<port>` while the app runs |
| Android phone or TV, no VPN mode | Not while HoleBridge is in the background; use **Open** | Not while HoleBridge is in the background |
| Android phone or TV, VPN mode | `<service>.<host>.internal` | `<service>.<host>.internal` |
| iPhone, iPad | Not yet (VPN mode later); use **Open** | Not while HoleBridge is in the background |
