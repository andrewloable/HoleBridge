# Host CLI, configuration and the app

Status: design. This is the interface the M2 MVP builds; later milestones are marked.

The Go binary `holebridge` hosts services. Connecting to a host is the app's job
([The app](#the-app)).

## Install

On the machine with the services, either:

```sh
curl -fsSL https://holebridge.loable.tech/install.sh | sh
```

The script detects the OS and architecture, downloads the release archive, checks its checksum, and
installs the single `holebridge` binary (pure Go with pears-go compiled in; no other runtime). Or
with Docker:

```sh
docker run -d --name holebridge --restart unless-stopped --network host \
  -v holebridge:/config ghcr.io/andrewloable/holebridge host
```

Host networking lets the LAN route and the targets on the host's network work as they would on bare
metal. The restart policy brings the host back after a reboot. Host networking behaves this way on
Linux; on Docker Desktop for macOS and Windows, run the installed binary instead. The `/config`
volume holds `host.json`, `app.key` and `identity.key`, so keep it across upgrades. A bind mount in place of the volume
must be owned by UID 65532 with mode 0700: the host refuses a config directory that is not owner-only.

To build the image from a checkout, run this from the repository root:

```sh
docker build -f packaging/docker/Dockerfile --build-arg VERSION=0.1.0 -t holebridge .
```

The image holds the license texts, LICENSE, THIRD_PARTY_NOTICES.md and the licenses/ tree of the release
archives, under `/usr/share/licenses/holebridge/`. `packaging/docker/test.sh` builds the image and checks
that it starts, starts again after a kill, writes its key files and carries those texts.

Keep the run command as written, without `-t` or `-it`. Docker writes the container's stdout to
`docker logs`, and the banner prints the key block only to a terminal. Without `-t` the log holds the
Hosting, LAN and Internet lines and no key. With `-t`, stdout is a terminal and the key block
would reach the log. To see the key, run `docker exec holebridge holebridge --config /config key`,
whose output goes to your terminal, not to the log.

- **Bare-metal installs:** start at boot with the systemd unit or the launchd LaunchDaemon in
  `packaging/` ([install.md](install.md)). On Windows, see [Windows service](#windows-service).
- **Upgrading:** run the same install command again, or pull the new image. Check the result with
  `holebridge --version`.

The install script works once the first release is published. The
image path above is a placeholder until the project registers it.

### Install script options

The script runs on Linux and macOS, on amd64 and arm64. By default it reads the GitHub releases of
`andrewloable/HoleBridge`: the latest release, or the one named by `HOLEBRIDGE_VERSION`. It downloads
`SHA256SUMS` and the archive for its OS and architecture, and checks the archive's SHA-256 against
`SHA256SUMS` before it unpacks anything. On a mismatch it installs nothing. The checksum comes from the
same release as the archive, so it catches a damaged or swapped download, not a compromised release.
The script never runs `sudo`.

| Variable | Meaning |
|---|---|
| `HOLEBRIDGE_BIN_DIR` | Where `holebridge` goes. Default: `/usr/local/bin` if it is writable, else `~/.local/bin`. |
| `HOLEBRIDGE_VERSION` | The release to install, such as `0.1.0`. Default: the latest release. The script stops if the archive is another version. |
| `HOLEBRIDGE_BASE_URL` | A directory URL that holds `SHA256SUMS` and the archives, such as a mirror. Replaces the GitHub release location. |
| `HOLEBRIDGE_ARCH` | `amd64` or `arm64`, instead of the detected architecture. Any other value is refused. |
| `HOLEBRIDGE_CONFIG` | The config directory. Default: `$XDG_CONFIG_HOME/holebridge`, else `~/.config/holebridge`. |

When `app.key` is missing, the script runs `holebridge app-key --new`, which creates the directory with
mode 0700 and the key with mode 0600. When it is present, the script leaves it alone. The script never
prints the key. Running the script again upgrades the binary and keeps `app.key`.

### Windows service

From a prompt opened as administrator:

```
holebridge service-install
sc start HoleBridge
```

`service-install` registers the service `HoleBridge`. It runs `holebridge host` at boot, with start
type automatic and the Local System account. The command line holds the path of `holebridge.exe` and
the config directory of the install command (`--config`, `HOLEBRIDGE_CONFIG`, else
`%APPDATA%\holebridge`), so the service reads the same `host.json`, `app.key` and `identity.key` as a host run by
hand. To change the path of `holebridge.exe` or the config directory, run `service-uninstall`, then
`service-install` again.

`service-uninstall` stops the service, waits up to 30 seconds for it to stop, and removes it. To
stop the service without removing it, run `sc stop HoleBridge`. A service that fails to start, for
example because a port is in use, stops with a service-specific exit code, which `sc query HoleBridge`
shows.

The service has no console, so its messages go to the Windows Event Log instead. Each log line of the
host is an event, and when the host stops with an error, that error is written as an error event. To
read them, open Event Viewer, go to Windows Logs > Application, and look for events from the source
`HoleBridge`. `service-install` registers that source, and `service-uninstall` removes it. The banner,
which shows the application key, is never written to the Event Log.

`holebridge status`, `service add` and `service rm` reach the running service through the same control pipe as a foreground host. The pipe
can be opened only by the account that owns it, which for a service running as Local System is the
Administrators group, so run these commands from a prompt opened as administrator.

## Commands

| Command | What it does |
|---|---|
| `holebridge share <target> [--name <n>] [--kind <k>]` | Host one service right now with a **new, temporary key**, printed with its QR code and link when stdout is a terminal. The link carries an application key of the share's own, never the deployment's, so a guest holds nothing once the share ends. The 9 symbols alone do not open a share: send the QR code or the link. |
| `holebridge host` | Run the host with the services in `host.json`. |
| `holebridge service add <name> <target> [--kind https\|http\|tcp\|udp] [--idle <duration>]` | Add a service to `host.json`. A name that is taken fails with `HB-SERVICE-EXISTS`. Without `--kind`, the host detects it ([service kinds](architecture.md#service-kinds)). |
| `holebridge service rm <name>` | Remove one. |
| `holebridge service ls` | List them with their kinds. |
| `holebridge key` | Print the host key, its QR code, its link and the [server identity](#server-identity) (creates the key on first use). |
| `holebridge key --rotate [--strong]` | Replace the key. `--strong` makes it 18 symbols long, for a host that wants no guessing risk ([security](security.md#the-key)); without it the new key is as long as the old one. On a running host it says so: the old key stays active until `holebridge host` restarts (M3: reloads). |
| `holebridge key --set <key>` | Use an existing key, to move a host to a new machine. |
| `holebridge key --pin` / `--no-pin` | Draw a [PIN](#pin) for the key and print it, or take it away. A running host asks for it from the next session on. |
| `holebridge key add <name> --services <a,b> [--strong] [--expires <duration>] [--pin]` | Make a [scoped key](#scoped-keys): an extra key that opens only these services. With `--expires 30m`, `2h` or `7d` it ends by itself. `--pin` draws a [PIN](#pin) for it. A name that is taken fails with `HB-KEY-EXISTS`. |
| `holebridge key show <name>` | Print a scoped key, its QR code and its link again. |
| `holebridge key ls` | List the keys by name with the services they open. It prints no key. |
| `holebridge key rm <name>` | Remove a scoped key. A running host closes its sessions at once. |
| `holebridge app-key` | Print the deployment's application key (a secret). Created at install or first run. |
| `holebridge app-key --new` / `--rotate` / `--set <hex>` | Create, replace or set it. Rotating cuts off every app until it is re-provisioned or rebuilt. |
| `holebridge status` | M3: what a running host is doing, from its control socket: its services and kinds, its NAT state, its [server identity](#server-identity), and its live sessions. Each session is one row with the name of its key (`main`, or a scoped key's), its route (`lan`, or `direct` for one over the DHT), its open streams and UDP flows, and the bytes it carried in and out. The relay setting is the one the host started with, so a changed relay shows after a restart. The output holds no key and no target address. |
| `holebridge service-install` | Windows only: register the `HoleBridge` service, which runs `holebridge host` at boot ([Windows service](#windows-service)). Run it from a prompt opened as administrator. |
| `holebridge service-uninstall` | Windows only: stop the `HoleBridge` service and remove it. |

Global options: `--config <dir>`, `--log-level <error|warn|info|debug>`, `--version`, `--help`.

Exit codes: `0` success, `1` failure, `2` bad usage. Every error message states the problem, the
cause and the fix, and carries a code. Its `More:` link opens that code's entry on the errors page of
the site (`/errors`), which `site/build.js` renders from the same catalog as `docs/errors.md`. Both
are generated from one catalog, `spec/errors.json`, shared by the Go host, the app and the engine;
CI fails on any `HB-` code missing from it. Example:

```
error HB-CONFIG-PERMS: host.json can be read by other users (mode 0644).
  The file holds the host key.
  Fix: chmod 600 ~/.config/holebridge/host.json
  More: https://holebridge.loable.tech/errors#hb-config-perms
```

### Targets

A target is where the **host** forwards a service:

| Written | Means |
|---|---|
| `8080` | `127.0.0.1:8080` |
| `192.168.1.20:445` | that address on the host's network |
| `nas.local:445` | resolved by the host when a stream opens |
| `[::1]:8080` | IPv6 |

### Service names

Lowercase letters, digits and `-`, 1 to 32 characters, starting with a letter or digit. `share`
names its single service after the target port (`8080`) unless `--name` says otherwise. A host holds
at most 64 services: `service add` and `host.json` refuse a 65th, and the app keeps only the first 64
valid names a host sends.

## Hosting

```sh
$ holebridge service add web 127.0.0.1:8080
$ holebridge service add jellyfin 8096
$ holebridge service add ssh 22 --kind tcp
$ holebridge service add dns 53 --kind udp
$ holebridge host
Hosting 4 services: dns (udp), jellyfin (http), ssh (tcp), web (https)
Key: 7KQ-M4X-9TR
     ▄▄▄▄▄▄▄ ▄▄ ▄▄▄▄▄▄▄
     █ ▄▄▄ █ ▄█ █ ▄▄▄ █      Scan with your phone, or open:
     █ ███ █ ▀▄ █ ███ █      https://holebridge.loable.tech/k#7KQM4X9TR.<application key>
     ▀▀▀▀▀▀▀ ▀▀ ▀▀▀▀▀▀▀
LAN: listening on 192.168.1.10
Internet: behind a router or firewall (NAT: consistent, so devices can connect directly)
```

The Internet line, here and in `holebridge status`, tells how the home line behaves. Behind most home
routers it reads as above. "The ports change" means a line, often one behind carrier NAT, that a phone
on a mobile network of the same kind cannot reach. "Reachable" means the port is open to everyone, as on
a server with a public address. "Unknown" means there is no answer from the internet yet.

The Hosting line lists the services sorted by name, not in the order they were added.

The example is the banner in a terminal. The key block (the `Key:` line, the QR code and the link) is
printed only when stdout is a terminal. The check is for a character device, so `/dev/null` passes it
too, and keeps nothing. When stdout is not a terminal, as under the systemd unit or launchd, in a pipe
or in `docker logs`, the banner prints the Hosting, LAN and Internet lines, and in place of the
key block the line `The key, QR code and link are not shown because stdout is not a terminal. Run
"holebridge key" to show them.` `holebridge key` always prints the key block. `share` follows the same
rule, and its hint says to run it in a terminal, since its temporary key is not kept.

**The QR code and link carry both halves of the key after the `#`:** the 9 symbols and the
deployment's application key (`https://holebridge.loable.tech/k#7KQM4X9TR.<application key>`). Browsers
never send that part to the web server, so holebridge.loable.tech never sees either. Share the QR code and
the link only with people you trust. Opening the link:

- opens the app with the key filled in, if the app is installed; the host is added when you tap
  **Add host**, so a page that opens the link cannot add a host on its own;
- otherwise opens a static page that sends you to the right app store and says "after installing,
  scan or open this link again". The stores never pass a link into a freshly installed app, so the
  app's first screen opens on **Scan QR** and **Paste link** (on a TV, **Add from phone**).

The same page serves the TV handoff link (`/h#...`). It holds no state, logs nothing, loads no
third-party scripts (any script on the page could read the key) and sets a strict Content Security
Policy.

`host` runs in the foreground; under Docker the restart policy keeps it up. A running host reloads
`host.json` when `service add` or `service rm` changes it: the command asks the host over the control
socket and says the change was applied. If the host cannot be asked, the command says to restart it.
SIGHUP (`kill -HUP <pid>`, the pid in `host.lock`) reloads it too.
A reload pushes the new service list to the connected apps. A changed key moves the host to the new
key and closes its sessions.

## Scoped keys

A scoped key opens only the services you name. Give a friend one for `minecraft`, and they see `minecraft` and
nothing else; your own key keeps opening everything.

```sh
$ holebridge key add friends --services minecraft
Key "friends" opens: minecraft
Key: 3F8-Q2W-K7D
     (QR code, then the link)
$ holebridge key ls
main     every service
friends  minecraft
$ holebridge key rm friends
```

- **It has its own application key**, drawn with it. Whoever gets the QR code or link holds no part of your own key,
  and `key rm` ends their access without touching your devices. Because of that, the 9 symbols alone are not
  enough on their second device: it needs the QR code or the link too.
- **A running host applies `add` and `rm` at once.** Sessions of a removed key close.
- **`service rm` takes the service out of every scoped key** and says which, so a later service with the same name is
  not opened to them.
- **It can end by itself:** `--expires 2d`. Within 10 seconds of that time the host stops the key and closes its
  sessions, downloads included. `key ls` shows the time, or `expired`; `host.json` holds it in UTC, and editing it
  there and restarting the host extends it. The host key never expires ([decisions](decisions.md) D45).
- In the app a scoped key is one more host. When it ended or was removed, the app says it can't reach the host.

The design is in [designs/scoped-keys.md](designs/scoped-keys.md).

## PIN

A PIN is a second secret for a key. The QR code and the link do not carry it, so a link that leaks opens nothing.

```sh
$ holebridge key --pin
PIN: 4821 9037
Tell it to people yourself: the QR code and the link do not carry it. It is not shown again.
$ holebridge key add friends --services minecraft --pin
$ holebridge key --no-pin
```

- **The host draws the 8 digits.** `--pin` again draws new ones. `holebridge key` and `key ls` say only that there is a PIN.
- **The app asks for it once** and keeps it in secure storage. After a change it asks again (`HB-PIN-WRONG`).
- **Sessions that are open stay open**; each new one needs the PIN.
- **After 5 wrong PINs in a row** the host looks at only one PIN a minute for that key, the right one included.

What it protects against, and what not: [security](security.md#the-pin-of-a-key).

## Server identity

Each host proves to the app that it is the same server as last time ([security](security.md#the-hosts-identity)).
`holebridge key` and `holebridge status` print its short form, such as `7KQM-4X9T-R2WD-8HPA`, and the app shows the same
one for the host. If another server answers under your key, the app stops and warns.

To move a host to a new machine, copy the whole config directory. If `identity.key` is missing there, each app warns
once, and you choose **Trust the new server** after you compared the codes.

## Configuration

### Location

| Platform | Directory |
|---|---|
| Linux, macOS | `$XDG_CONFIG_HOME/holebridge`, else `~/.config/holebridge` |
| Windows | `%APPDATA%\holebridge` |
| Docker | `/config` (a volume) |

`--config <dir>` or `HOLEBRIDGE_CONFIG` overrides it. Two hosts on one machine use two directories
and two sets of LAN ports; a port already taken fails with `HB-LAN-PORT-IN-USE` and the fix.
`holebridge share` keeps no `host.json` and uses the default LAN ports, so it fails the same way beside a running host or another share.

`HOLEBRIDGE_BOOTSTRAP` takes a comma-separated list of `host:port` nodes and replaces the public
bootstrap nodes that `host` and `share` use. It is for testing on a private network only.

### `host.json`

```json
{
  "key": "7KQ-M4X-9TR",
  "services": {
    "web": { "target": "127.0.0.1:8080" },
    "jellyfin": { "target": "127.0.0.1:8096", "origins": ["http://jellyfin.example:8096"] },
    "ssh": { "target": "127.0.0.1:22", "kind": "tcp", "idle": "8h" },
    "dns": { "target": "127.0.0.1:53", "kind": "udp" }
  },
  "lan": { "enabled": true },
  "limits": {}
}
```

| Field | Default | Notes |
|---|---|---|
| `key` | created on first `key` or `host` | A secret. The file must be mode `0600` ([security.md](security.md#rules-for-implementers)). |
| `pin` | none | The [PIN](#pin) of the host key: 8 digits. Written by `key --pin`. |
| `keys.<name>` | none | The [scoped keys](#scoped-keys): `key`, its own `appKey`, the `services` it opens and, when it ends by itself, `expires`, each of which must exist. At most 16. Written by `key add`. |
| `services.<name>.target` | required | See [Targets](#targets). |
| `services.<name>.kind` | detected | Set it to skip detection; `tcp` and `udp` services are never probed with HTTP. `udp` must be set explicitly. |
| `services.<name>.origins` | none | Web services only: the origins the service uses in its own absolute links, sent to key holders so the in-app browser can map them. |
| `services.<name>.idle` | off | Close a stream after this long with no bytes either way. For `udp` services it replaces the 60 s flow idle timeout. |
| `lan.enabled` | `true` | The LAN responder and listener ([architecture.md](architecture.md#lan-route)). Turn off on untrusted networks. The host's OS firewall must allow these ports from its LAN. |
| `lan.discoveryPort`, `lan.port` | chosen in M1 | UDP probe port and TCP session port. |
| `limits` | see [architecture.md](architecture.md#limits) | Overrides, e.g. `{ "sessionsPerKey": 8 }`. |

The CLI writes a `lan` or `limits` value only when it differs from its default or the file already
holds it, so a later release that changes a default reaches every host that never set it.

Detected kinds live in a state file next to `host.json`, not in it. The application key is not in
`host.json` either: it lives in `app.key` in the same directory (mode `0600`,
[security.md](security.md#the-application-key)). `identity.key`, next to it and `0600` too, is the host's
[identity](#server-identity), made on first use. Never replace it: every app would warn.

JSON, not YAML or TOML: Go reads it with the standard library, and the CLI's `service` commands
write it, so few people edit it by hand.

## The app

One Flutter app for TVs, phones and desktops.

**Adding a host.** An app needs both halves, the 9 symbols and the deployment's application key:
- **Phones and laptops:** scan the host's QR code or open its link. Both carry both halves. On a phone,
  **Scan QR** opens the camera in the app and asks for the camera permission the first time; the picture stays
  on the phone ([decisions](decisions.md) D43). On a computer, use **Paste link**. On an iPhone, the app says before
  the first host why iOS asks for access to the local network.
- **Typing the 9 symbols**, or the 18 of a strong key (groups of three, built for a remote; case and dashes do not
  matter) works once the app already holds that deployment's application key: from an earlier
  pairing or handoff, or compiled into a self-built app. The app tries each application key it holds.
  The key part of a key link reads the same way, after the fragment is percent-decoded
  ([security](security.md#the-key)). The application key in a link is always 64 lowercase hex digits.
- **TV:** choose **Add from phone**. The TV shows a QR code, with a countdown of 5 minutes; scan it with a
  phone that already has the host, pick the host and confirm it with **Send**, and the phone sends it,
  application key included, over your home network. Both must be on the same network. When the code
  runs out the TV shows `HB-HANDOFF-EXPIRED` with **Try again**, which shows a new code; leaving the
  screen cancels the code. The host the TV receives is added under its own name, or under that name with
  a number after it (such as "Living room 2") when another host has the name, and the TV opens it. **Scan QR** and **Paste link** in the phone's app take the TV's code as well
  ([handoff](architecture.md#adding-a-host-to-a-tv-handoff)).

The app keeps keys and application keys in secure storage.

**Several hosts.** The app opens on the first host. **Hosts**, the server icon in the app bar of a host's screen, lists
every host: choose one to open it, **Add host** to add another, the pencil to rename one and the bin to remove one. A
removal asks first, then the app forgets the host's key and everything saved for it. A host's name is only in
this app and is part of its VPN names, so two hosts cannot have names that differ only in case, spaces or signs.
After `holebridge key --rotate`, remove the host and add it again with the new key.

**Connecting.** The app tries the LAN first, then the internet, and opens a session on demand
([sessions](architecture.md#sessions-and-reconnects)).
Opening a host's screen connects it. Until the session is up, a tcp or udp tile reads
"Not connected yet" and **Copy address** is off.

```
Living room server                                   ● LAN
  web        https   [Open]   [Use the native app]
  jellyfin   http    [Open]   [Use the native app]
  ssh        tcp     127.0.0.1:53817  [Copy address]
  dns        udp     127.0.0.1:5353   [Copy address]
```

- **Route badge:** LAN or Direct. "Looking for host..." while a lookup runs; "Can't reach
  host" (with its error code) only when a lookup has given up: at once when it fails at once, or
  after at most 60 s when no host answers. The app retries on its own.
- **Open** loads the service at its address with the matching scheme (`https://` or `http://`), in the
  in-app browser ([in-app browser](architecture.md#the-in-app-browser)) on Android, iOS and macOS. On
  Android each service gets its own cookies and storage where the system WebView supports it; otherwise,
  and on iOS and macOS for now, the services share one store and the browser warns that logins can
  collide between services. Windows and Linux desktop open the system browser, with the same warning.
  A TV with no usable WebView shows the service's address instead ("Address of this service:") and
  starts no browser. On a TV the in-app browser has a D-pad cursor.
- **Use the native app**, on every web service, copies the address for the service's own app,
  e.g. Jellyfin's TV app.
- **Copy address** is for non-web services: point an SSH client, database tool or game at it.
  For tcp and udp services alike it copies `127.0.0.1:<port>`. With VPN mode on, it copies the
  service's name instead (`ssh.living-room.internal`). Services of kind `unknown` also offer
  **Try opening**.
- **Local ports** (without VPN mode). For each service the app tries the service's own port (sent as
  a hint; the target address never is). If that port is taken or not allowed, the operating system
  picks a free one, and the app keeps it per host and service so the address you saved in other apps
  stays valid. You can set a port by hand: long-press the service's tile, or press Select on its
  name with the TV remote, type a port from 1 to 65535 and Save. The app then connects the host
  again so the new port is bound.

**Settings** opens from the gear button in the app bar of the add-host screen and of each host's
screen; the TV remote reaches the button with the D-pad. **Diagnostics** is a row in Settings.

**Settings:**

| Setting | Does |
|---|---|
| **VPN mode** | Android now, iOS from M5: the app works like a VPN app. Every app on the device reaches the services by name (`jellyfin.living-room.internal`), even with HoleBridge closed; nothing else goes through it, and it sends nothing while idle. Takes the device's one VPN slot ([architecture.md](architecture.md#vpn-mode-android-and-ios)). |
| **Share with my network** | Without VPN mode, per host, off by default: bind `0.0.0.0` instead of `127.0.0.1`, so other devices on this network can use the services. Shows a warning. |
| **Diagnostics** | The route tried, NAT type, last error code and versions. **Copy diagnostics** and **Report a problem** (a prefilled GitHub issue) never include keys, addresses or service names. |
| **Start at login** | Desktop only, off by default: the app starts when you sign in. On a Mac it needs macOS 13 or later, and the system can ask for approval under **Login Items** in System Settings. |

**Desktop tray** (macOS, Windows and Linux). The app has a tray icon. Its menu lists **Open HoleBridge**, then
each host with its route (lan, direct, looking or unreachable), then **Quit**. Closing the window hides
it to the tray and the engine keeps running, so the services stay reachable. **Quit** in the tray stops the
engine and ends the app. Starting HoleBridge again while it runs shows the window of the app that is already
running. On Linux the tray icon needs `libayatana-appindicator3` or `libappindicator3`, and GNOME needs its
AppIndicator extension. Without a tray icon, closing the window ends the app.
