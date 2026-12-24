# Installing the host

How to install the HoleBridge host, give it a first service, pair an app, keep it up to date and run it
at boot, and what to do when it reports an error. The full command reference and `host.json` are in
[cli.md](cli.md); the security rules are in [security.md](security.md).

## Install

On the machine with the services, run the install script:

```sh
curl -fsSL https://holebridge.loable.tech/install.sh | sh
```

It runs on Linux and macOS, on amd64 and arm64. It downloads the release archive for the machine,
checks its SHA-256 against the release's `SHA256SUMS` before it unpacks anything, and installs the
single `holebridge` binary: in `/usr/local/bin` if that is writable, else in `~/.local/bin`. It never
runs `sudo`. Its environment variables (another directory, a pinned version, a mirror) are in
[cli.md, install script options](cli.md#install-script-options). Check the result:

```sh
holebridge --version
```

Or run the host with Docker, on Linux:

```sh
docker run -d --name holebridge --restart unless-stopped --network host \
  -v holebridge:/config ghcr.io/andrewloable/holebridge host
```

Host networking lets the LAN route and the targets on the host's network work as on bare metal, and the
restart policy brings the host back after a reboot. On Docker Desktop for macOS and Windows, host
networking does not behave this way: run the installed binary there instead. The `/config` volume holds
`host.json`, `app.key` and `identity.key`, so keep it across upgrades. Keep the command without `-t` or `-it`, so the key
never reaches `docker logs` ([Keys and the banner](#keys-and-the-banner)). More, including building the
image yourself, is in [cli.md, install](cli.md#install). For docker compose, beside Jellyfin or on its own,
see the [compose examples](../packaging/compose/README.md).

On Windows, install the binary from the release archive and run the host as a Windows service
([cli.md, Windows service](cli.md#windows-service)).

The install script works once the site at `holebridge.loable.tech` is online ([decisions](decisions.md) D50). The
image path is a placeholder until the project registers it.

## The application key

Each deployment has its own application key, a 256-bit secret ([security.md](security.md#the-application-key)).
The install script creates it in the config directory as `app.key` (mode 0600, in a directory of mode
0700) when there is none, and leaves an existing one alone. It never prints it. To see it:

```sh
holebridge app-key
```

An app needs the application key and the host's 9-character key to find the host. The host's QR code
and link carry both, which is how an app gets them when you pair it:

```
https://holebridge.loable.tech/k#7KQM4X9TR.<application key>
```

**The QR code and the link are secrets.** Anyone who has them can reach your services. Share them only
with people you trust, and do not post them in a chat, an issue or a screenshot. Browsers never send
the part after `#` to the web server, so holebridge.loable.tech never sees it. If the application key leaks,
`holebridge app-key --rotate` replaces it, and every app has to be paired again.

## First service

Add a service, then start the host:

```sh
holebridge service add web 127.0.0.1:8080
holebridge host
```

A target written as a port alone, such as `8080`, means `127.0.0.1:8080`; an address on the host's
network works too ([cli.md, targets](cli.md#targets)). Without `--kind`, the host checks whether the
service speaks HTTPS or HTTP ([service kinds](architecture.md#service-kinds)). A UDP service is never
detected: add it with `--kind udp`.

In a terminal, `holebridge host` prints its key, a QR code and the link. Scan the QR code with your
phone, or open the link on it: that opens the app with the key filled in, and the host is added when you
tap **Add host**. On a TV, use **Add from phone** in the app. If the key block is not shown (stdout is
not a terminal), run:

```sh
holebridge key
```

A running host picks up `holebridge service add` and `holebridge service rm` at once and pushes the new
list to the connected apps.

To share one port right now with a temporary key instead, run `holebridge share 8080`. Its key dies with
the process.

## Upgrading

Run the install command again, or pull the new image and start the container again with the same
command. The install keeps `host.json`, `app.key` and `identity.key`, and so does the Docker volume. Check
the version:

```sh
holebridge --version
```

A host that runs as a service needs a restart to use the new binary (see the restart command of each
service below). If the app reports `HB-VERSION-MISMATCH` after an upgrade, the app and the host speak
different protocol versions: update the other side.

## Running at boot

On Linux and macOS the host runs as a service that starts at boot: a systemd unit or a launchd
LaunchDaemon, both in `packaging/`. On Windows it is a Windows service
([cli.md, Windows service](cli.md#windows-service)).

Both services run the host as a dedicated, unprivileged account with its own config directory. Neither
one holds a key: the keys live in files in that directory.

The binary goes in `/usr/local/bin/holebridge`. Both units expect it there. The install script
(`packaging/install.sh`, see [cli.md, install](cli.md#install) and its
[options](cli.md#install-script-options)) puts it there when that directory is writable. To copy the
binary by hand instead:

```sh
sudo install -m 0755 holebridge /usr/local/bin/holebridge
holebridge --version
```

If the binary is elsewhere, change `ExecStart` in the unit or `ProgramArguments` in the plist.

Run every `holebridge` command that writes to the config directory as the service user (`sudo -u`,
below). A file that root creates there is not readable by the service, and the host then fails to
start.

### Linux (systemd)

The unit is [`packaging/systemd/holebridge.service`](../packaging/systemd/holebridge.service). It runs
`holebridge host` as the `holebridge` user with `HOLEBRIDGE_CONFIG=/var/lib/holebridge`. systemd creates
that directory as the `StateDirectory`, with mode 0700 and owned by `holebridge`.

1. Create the user and its config directory:

   ```sh
   sudo useradd --system --user-group --no-create-home --home-dir /var/lib/holebridge --shell /usr/sbin/nologin holebridge
   sudo install -d -m 0700 -o holebridge -g holebridge /var/lib/holebridge
   ```

2. Add the services, as the service user:

   ```sh
   sudo -u holebridge /usr/local/bin/holebridge --config /var/lib/holebridge service add web 127.0.0.1:8080
   ```

3. Install the unit, start it and enable it for boot:

   ```sh
   sudo install -m 0644 packaging/systemd/holebridge.service /etc/systemd/system/holebridge.service
   sudo systemctl daemon-reload
   sudo systemctl enable --now holebridge
   systemctl status holebridge
   ```

   `enable` starts the host at every boot. `Restart=on-failure` restarts it after a failure.

4. Read the host's key and its link. This is how you pair an app, since the banner under the service
   does not show them (see [Keys and the banner](#keys-and-the-banner)):

   ```sh
   sudo -u holebridge /usr/local/bin/holebridge --config /var/lib/holebridge key
   ```

Logs go to the journal: `journalctl -u holebridge`. After an upgrade of the binary, run
`sudo systemctl restart holebridge`. To stop it and keep it from starting at boot, run
`sudo systemctl disable --now holebridge`.

### macOS (launchd)

The plist is [`packaging/launchd/holebridge.plist`](../packaging/launchd/holebridge.plist). It is a
LaunchDaemon with the label `tech.loable.holebridge.host`. It runs `holebridge host` as the `_holebridge`
user with `HOLEBRIDGE_CONFIG=/var/db/holebridge`.

1. Create the account. Pick IDs below 500 that no account uses (list them with
   `dscl . -list /Users UniqueID`); 301 is an example:

   ```sh
   sudo dscl . -create /Groups/_holebridge
   sudo dscl . -create /Groups/_holebridge PrimaryGroupID 301
   sudo dscl . -create /Users/_holebridge
   sudo dscl . -create /Users/_holebridge UniqueID 301
   sudo dscl . -create /Users/_holebridge PrimaryGroupID 301
   sudo dscl . -create /Users/_holebridge UserShell /usr/bin/false
   sudo dscl . -create /Users/_holebridge NFSHomeDirectory /var/empty
   sudo dscl . -create /Users/_holebridge RealName "HoleBridge host"
   sudo dscl . -create /Users/_holebridge IsHidden 1
   ```

2. Create the config directory:

   ```sh
   sudo install -d -m 0700 -o _holebridge -g _holebridge /var/db/holebridge
   ```

3. Add the services, as the service user:

   ```sh
   sudo -u _holebridge /usr/local/bin/holebridge --config /var/db/holebridge service add web 127.0.0.1:8080
   ```

4. Install the plist and load it. It must be owned by `root:wheel`, or launchd refuses to load it:

   ```sh
   sudo install -o root -g wheel -m 0644 packaging/launchd/holebridge.plist /Library/LaunchDaemons/tech.loable.holebridge.host.plist
   sudo launchctl bootstrap system /Library/LaunchDaemons/tech.loable.holebridge.host.plist
   sudo launchctl print system/tech.loable.holebridge.host
   ```

   A plist in `/Library/LaunchDaemons` loads at every boot (`RunAtLoad`). `KeepAlive` restarts the host
   after an unsuccessful exit.

5. Read the host's key and its link:

   ```sh
   sudo -u _holebridge /usr/local/bin/holebridge --config /var/db/holebridge key
   ```

The log is `/var/db/holebridge/host.log`, in the host's own folder, so reading it takes `sudo`. After an upgrade of the binary, run
`sudo launchctl kickstart -k system/tech.loable.holebridge.host`. To stop the host until the next boot, run
`sudo launchctl bootout system/tech.loable.holebridge.host`. To stop it for good, also delete
`/Library/LaunchDaemons/tech.loable.holebridge.host.plist`.

If the macOS application firewall is on, allow `holebridge` to accept incoming connections
(System Settings, Network, Firewall). Otherwise the LAN route cannot reach the host.

## Keys and the banner

The host has three secrets in its config directory: `host.json` holds the host key, `app.key` holds
the application key ([security.md](security.md#the-key)), and `identity.key` proves to the apps that it is the
same server as before ([server identity](cli.md#server-identity)). None of them is in a unit, a plist, a command line
or the environment. Protect the directory: it must be mode 0700 and owned by the service user, and
the host refuses to start otherwise.

When the host starts in a terminal, it prints a banner with the key, a QR code and a link. The link
carries the application key too, so the banner prints that key block only when stdout is a terminal.
When stdout is not a terminal, the banner prints its Hosting, LAN and Internet lines and a line
that says the key is not shown, so the key never reaches the journal. Under both units, stdout goes to
a log: the journal under systemd, and `/var/db/holebridge/host.log` under launchd, where the plist sets
`StandardOutPath` and `StandardErrorPath` to that file. So the log holds the banner's Hosting, LAN,
and Internet lines and the line that says the key is not shown, and never the key block. Use
`holebridge key` as in the steps above to get the same QR code and link on your terminal, and
`holebridge app-key` to print the application key by itself.

The host's log goes to the journal (Linux) or `/var/db/holebridge/host.log` (macOS). The host must never
log a key ([security.md](security.md#rules-for-implementers)).

Never share `identity.key`. Treat the QR code, the link and `app.key` as secrets: share them only with people you trust
([security.md](security.md#the-key)).

## Troubleshooting

**The log says "not on the internet yet, trying again".** The host started before it could reach the internet.
It keeps running and trying. Meanwhile devices at home reach it over the LAN route, if that is on.

Every error carries a code. Its entry in [errors.md](errors.md) gives the problem, the cause and the
fix; these are the ones an install meets most:

| Code | What to do |
|---|---|
| [`HB-CONFIG-DIR-PERMS`](errors.md#hb-config-dir-perms) | The config directory is not owner-only: `chmod 700` it (the service's directory belongs to the service user). |
| [`HB-CONFIG-PERMS`](errors.md#hb-config-perms), [`HB-APPKEY-PERMS`](errors.md#hb-appkey-perms) | `host.json` or `app.key` can be read by other users: `chmod 600` the file. |
| [`HB-CONFIG-INVALID`](errors.md#hb-config-invalid) | Fix the value the message names in `host.json`, or point `--config` or `HOLEBRIDGE_CONFIG` at the right directory. |
| [`HB-APPKEY-MISSING`](errors.md#hb-appkey-missing) | There is no `app.key`: run `holebridge app-key --new` on the host, then pair the apps again. |
| [`HB-LAN-PORT-IN-USE`](errors.md#hb-lan-port-in-use) | Another program, or a second host, holds a LAN port. Stop it, or set `lan.port` and `lan.discoveryPort` in `host.json`. |
| [`HB-NOT-RUNNING`](errors.md#hb-not-running) | `holebridge status` found no running host for this config directory. Start it, or pass the `--config` of the one that runs. |
| [`HB-TARGET-REFUSED`](errors.md#hb-target-refused), [`HB-TARGET-TIMEOUT`](errors.md#hb-target-timeout) | The service behind a target is down or the target is wrong: start the service, or fix the target with `holebridge service rm` and `holebridge service add`. |
| [`HB-LOOKUP-TIMEOUT`](errors.md#hb-lookup-timeout) | The app cannot reach the host: check that the host runs and that the app has the right key. The app keeps trying. |
| [`HB-KEY-INVALID`](errors.md#hb-key-invalid), [`HB-APPKEY-INVALID`](errors.md#hb-appkey-invalid) | A typed or copied key is wrong: scan the QR code again, or copy the key from `holebridge key`. |
| [`HB-VERSION-MISMATCH`](errors.md#hb-version-mismatch) | Update the app from its store, or run the install script again on the host. |
