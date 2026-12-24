# Decisions

Each entry: what was decided, why, and what was turned down. **Decided** entries change only with
a new entry that supersedes them. **Proposed** entries stand until the owner confirms or the named
milestone settles them.

## D1. Go host, Flutter app, Holepunch engine in a Bare worklet — Decided, superseded in part by D31 and D34

**Superseded for the host and relay by D31:** they no longer run a `bare` worklet; they use
pears-go, a pure-Go Pear library in this repo (D32). **Refined for the app by D34:** the app runs
HoleBridge's own JS engine in a Bare worklet through flutter_pear_bare, not flutter_pear's pear-end.
What stands: a Go host, a Flutter app, and the Holepunch stack in JavaScript on the app. The
original text follows.

The host (and the relay) is a Go program; the client is a Flutter app for TVs, phones and desktops.
Both run the peer-to-peer engine, JavaScript on the Holepunch stack, in a Bare worklet from
flutter_pear's pear-end: in-process on mobile through Bare Kit, and as a `bare` child process on
desktops and on the Go host.

Holepunch's stack (`hyperdht`, `udx-native`, `@hyperswarm/secret-stream`, `protomux`) exists in
JavaScript only. Go and Dart therefore drive the engine instead of reimplementing it.

Turned down: a pure Go reimplementation of HyperDHT, UDX and the Noise handshake (a project of its
own, tracking upstream forever); a Node.js host (Go is the owner's choice: one binary, service
management, cross-compiling).

## D2. Dial the host's public key with HyperDHT, not Hyperswarm topics — Decided

The app derives the host's public key and calls `dht.connect` on it, with a key-derived client key
pair the host's firewall checks. Compared with topics, this authenticates the host in the Noise
handshake itself, has no announcement race, and keeps one stable identity across restarts.
[architecture.md](architecture.md#why-the-app-dials-a-public-key-not-a-hyperswarm-topic) has the
detail.

Cost: none upstream since D34. The app engine calls `hyperdht` directly, and pears-go implements
the same on the host.

## D3. The key: 9 symbols of Crockford Base32, Argon2id derivation — Decided (parameters Proposed until M1)

Nine symbols is the owner's requirement. Crockford Base32 gives the most bits per symbol (45 in
all) while staying case-insensitive and free of look-alikes, which matters on a TV remote. All
nine symbols are entropy; there is no check symbol. The full specification and the guessing-cost
analysis are in [security.md](security.md).

Turned down: digits only (30 bits in 9 symbols); base58 (case-sensitive, hard to read aloud and to
type on a TV); 8 symbols plus a check symbol (gives up 5 bits to catch typos, which a failed lookup
reports anyway).

## D4. One session per app and host; streams multiplexed with credit flow control — Decided

Every TCP connection rides one Noise session as a stream on a Protomux channel, paced by
per-stream credit stated by each receiver. UDP flows share the same session (D33).

Turned down: one DHT connection per TCP connection. It is simpler, but every new connection pays a
DHT lookup and handshake, often seconds, and a browser opens dozens.

Accepted cost: one ordered transport, so packet loss delays all streams together (as HTTP/2).

## D5. The data path stays inside the worklet — Proposed (M1), app only since D31

Since D31 this applies to the app only; the Go host moves bytes in-process.

On the app, the worklet owns the local sockets; Dart only sends commands and receives events. One
app-side implementation of protocol and multiplexer, no IPC hop for the data, real local
backpressure.
[architecture.md](architecture.md#why-the-apps-data-path-stays-inside-the-worklet-proposed).

**Pass rule (eng D8).** On the slowest supported Android TV box, one LAN-route stream must sustain at
least 80 Mbit/s, and four concurrent streams at least 80 Mbit/s combined, with the engine using at
most one CPU core.

**Fallback.** It applies on a platform that misses that bar, or where the worklet cannot open
loopback listeners: the worklet carries session messages, and Dart multiplexes and owns the
sockets.

## D6. Three routes: LAN, direct, relay — Decided, refined 2026-10-10

**Refined 2026-10-10:** HyperDHT does not retry through the relay by itself. The engine offers the relay when its own NAT randomizes, and after a failed punch it dials once more with the relay forced (lib/connect.js). The three routes and the choice between them stand as decided.

- **LAN**, found by a signed unicast UDP probe, then Noise over TCP. Same-network peers often cannot
  reach each other through the DHT (router hairpinning), and that is HoleBridge's most common case.
- **Direct**, hole-punched by HyperDHT.
- **Relay**, an owner-run blind relay, for when both ends are behind randomizing NATs, where
  HyperDHT does not even attempt a punch.

Every route carries the same authenticated session and protocol. The app prefers LAN, then
HyperDHT, and the engine falls back to the relay when a punch fails (HyperDHT does not retry by itself). It re-evaluates on network changes.
[architecture.md](architecture.md#routes).

Turned down: broadcast or mDNS discovery (dropped by many Android Wi-Fi drivers without a
multicast lock; sending broadcast on iOS needs a special entitlement); reading the Wi-Fi SSID to
detect "home" (needs location permission on Android).

## D7. Relays are owner-run, and their code ships here — Decided

`holebridge relay` is the same Go binary in relay mode. A relay serves only members holding its
relay key. HoleBridge ships no relay address and no default relay key: a user without a relay
connects exactly as before, over LAN or direct routes.

## D8. The host forwards only to configured targets — Decided

An app names a service; only the host's configuration maps names to addresses. HoleBridge must
never be an open proxy into the host's network.

## D9. App listeners bind 127.0.0.1 by default — Decided

Exposing a host's services to the app device's whole network must be a per-host choice, never a
default. The TV's handoff listener (D36) is the one app listener on the LAN: it carries no service,
lives at most 5 minutes and accepts only a box sealed to it. In VPN mode (D37) the service addresses
exist only on the device's own VPN interface.

## D10. Host configuration is JSON — Decided

Go reads it with the standard library, and the CLI writes it. Turned down: YAML and TOML, a
dependency each, for comments.

## D11. MIT license, clean room from Holesail — Decided

Holesail is AGPL-3.0. HoleBridge may read its documentation and must never copy its code.

## D12. Exact pins — Decided, refined by D31, D32 and D34

Originally flutter_pear in the app and its bundle by sha256 in the host. Now:
- **App:** flutter_pear_bare and the app engine's Holepunch dependencies, pinned exactly in its
  lockfile (D34).
- **Host and relay:** the Go module's dependencies in `go.sum`. pears-go lives in the same module
  (D31, D32), so it moves with the host.

The key derivation depends on `sodium-universal` (JS) and pears-go's Go crypto producing the same
output forever, and pears-go must match the hyperdht release the app engine pins. Versions move
together and deliberately.

## D13. Many services per key, by name; scoped keys as extra DHT servers — Decided

One host serves many named services under one key (the owner's main requirement). M4's scoped keys
are further DHT servers in the same engine and on the same DHT node, each admitting its own client
key and serving its own subset of services.

## D14. Idle timeout per service, off by default — Decided

A fixed idle timeout suits HTTP, but a generic tunnel carries SSH and databases, whose connections
sit idle for hours.

## D15. Tests at each layer, no extra frameworks — Decided

Updated for D31 and D34.

- **App engine (JS):** its own tests in `app/engine/`, end to end on `hyperdht/testnet` (a DHT on
  localhost), so tests need no internet and no second machine.
- **pears-go and the Go host:** `go test`, with pears-go checked against libsodium and Holepunch
  wire vectors.
- **Interop:** Go↔JS tests in CI, the Go host against the JS app engine on a local testnet, plus the
  shared vectors in `spec/vectors/`.
- **App:** `flutter test`, with a fake of the engine IPC for unit tests.
- **Real networks:** a written checklist run by hand (LAN, direct, relay, mobile data, TV), always with a
  Linux, Windows or macOS host (D41).

## D16. The first usable release covers every route and every network switch — Decided

The MVP includes the LAN, direct and relay routes, `holebridge relay`, and stream resume across
network and route changes. "Just works everywhere" is the product (office-hours approach A,
[design](designs/p2p-tunnel-mvp.md)).

Turned down:
- **A browser proxy giving each service its own origin, with the engine in an iOS Network Extension
  (approach B).** Too unproven for the first release.
- **Per-service virtual addresses through the OS VPN interface (approach C).** It would start
  turning a tunnel into a network (D30). It also takes the device's single VPN slot and needs a Go
  network stack plus Bare in one process. (Adopted later for phones and TVs by D37, with a C network
  stack and the tunnel rules of D30 kept.)

## D17. Sessions open on demand — Decided

HoleBridge is a tunnel to services (D30), so a connection exists only while it is used. A session
opens when a service is used and closes 5 minutes after its last stream closes, so nothing runs over
the network while idle.

On Android and iOS, VPN mode (D37) keeps the services reachable while the app is closed; a session
still opens only when a service is used.
[architecture.md](architecture.md#sessions-and-reconnects) has the per-platform table.

## D18. The in-app browser is the default for web services — Decided, WebView chosen in D40

It keeps storage separate per service, pins self-signed certificates on first use, and maps links to
the service's own origins. Each platform falls back by M1 spike result:
- a shared store with a warning;
- the system browser, on Linux desktop.

Its known limits (name-based virtual hosts, OAuth redirect URIs, `Secure` cookies on `http`) are
listed, not fixed, in the MVP. [architecture.md](architecture.md#the-in-app-browser).

## D19. `origins` is the only target detail ever sent, and only by opt-in — Decided

This narrows "the target address is never sent". A host owner may list a web service's own
origins; only those are sent, only for web kinds, only to key holders. Nothing is derived from the
target automatically.

## D20. The host classifies services; the app never probes — Decided

Explicit `--kind`, or detection by the Go host with stated timeouts, where an inconclusive result
never downgrades a known web kind. Detected kinds persist across restarts.
[architecture.md](architecture.md#service-kinds).

## D21. QR code and https link, key after the `#` — Decided, refined 2026-10-10

**Refined 2026-10-10:** `holebridge host` and `holebridge share` print the key block (the `Key:` line, the QR code and the link) only when stdout is a terminal. When stdout is a file, a pipe, the journal or docker logs, they print their other banner lines and one line that says how to show the key. `holebridge key` always prints it. Why: the link carries the application key (D35), and services send stdout to a log ([security.md](security.md#rules-for-implementers)). See [cli.md](cli.md#hosting), the Hosting section. The terminal check is the standard library's character-device check, so `/dev/null` counts as a terminal and keeps nothing.

`holebridge host`, `holebridge key` and `holebridge share` print the key, a terminal QR code and
`https://holebridge.loable.tech/k#KEY.APPKEY`, which carries both halves of the key (D35). The fragment
never reaches the web server. The link opens the app, or a static page that sends you to the store.
Typing the 9 symbols works once the app holds the application key; a TV gets the host from a
phone instead (D36).

Turned down: a `holebridge://` link only, which does nothing on a phone without the app.

## D22. Install: one script, or Docker — Decided

`curl … | sh` installs the binary, checksum-verified (since D31 it needs no `bare` or bundle); a
Docker image runs the host with a restart policy. Both create the deployment's `app.key` (D35).

Turned down for the MVP: Homebrew, apt and winget packages, which mean three pipelines before the
first release.

## D23. Connect order: LAN first, then the DHT — Decided

The owner kept the sequential order: a brief LAN probe, then the DHT lookup. A connect away from home
pays about 1.5 s more.

Turned down: starting the derivation on the ninth character and racing the LAN probe against the
DHT.

## D24. Android TV: a cursor in the browser, and a native-app hint — Decided

The TV browser gets a D-pad cursor mode. Web service tiles also offer **Use the native app**, which
copies the address for the service's own TV app.

## D25. Errors have codes and docs; the app has a diagnostics screen — Decided

- Every app and host error states the problem, the cause and the fix, and carries a code
  (`HB-LOOKUP-TIMEOUT`) linking to `docs/errors.md`.
- The app's diagnostics screen copies, or files as a GitHub issue, the route, NAT type, relay status,
  last error and versions, with keys, addresses and service names redacted.

## D26. No compatibility promise before 1.0 — Decided

An app and a host speaking different protocol versions may not work together. The mismatch error
names which side to update and how (the store or the install script).

Turned down: a v1 promise (any v1 app with any v1 host, v2 kept beside v1 for 12 months).

## D27. Start at boot: Docker's restart policy now, service units in M6 — Decided

Bare-metal hosts do not start at boot until M6's systemd, launchd and Windows units.

Turned down: `holebridge autostart` in the MVP.

## D28. Key decisions are taken before the derivation freezes — Decided

Q2 (key length; the extra secret became the application key in D35) is decided at M1 exit, before
the derivation and test vector freeze. Whether scoped keys join the MVP is decided before the M2
build. The M2 release gate only checks that both are recorded here.

## D29. Engine development loop: a flutter_pear branch with local overrides — Superseded by D34

Since D34 the app engine lives in this repo, so there is no flutter_pear branch or override loop:
engine and app change in the same commit.

Since D31 the Go host runs no bundle, so `--dev-bundle` was already gone. The original text
follows.

While M2 is built, engine work happens on a flutter_pear branch:
- the app points `dependency_overrides` at a local checkout;
- (until D31) the Go host accepted `--dev-bundle <path>`, refused in release builds. Dropped: the
  host now runs no bundle.

flutter_pear releases are published at milestone ends, and release builds keep the exact pins of
D12.

Turned down: publishing a flutter_pear release for every engine change.

## D30. HoleBridge is a peer-to-peer tunnel, not a mesh — Decided

HoleBridge is a peer-to-peer tunnel, like holesail.io. A host shares named services; an app holding
the key connects straight to that host, over the LAN, a hole-punched path or the owner's relay.
- **Not a mesh.** Devices never join a network, never get addresses on one, and never see each
  other. On Android and iOS the app uses the system's VPN mechanism (D37), but only to reach one
  host's services by name.
- **One app, one host.** An app talks to one host per key; hosts never talk to each other.

Turned down: features that need network membership, such as device-to-device reachability, subnet
routing or virtual addresses for every device.

## D31. The host and relay use a Go Pear library; the app keeps flutter_pear — Decided, app part refined by D34

Since D34 the app's engine is HoleBridge's own Bare bundle in this repo, run through
flutter_pear_bare; flutter_pear itself is not modified.

No usable Go implementation of the Holepunch stack exists today. The only Go HyperDHT is from 2021,
targets the pre-UDX protocol, and cannot talk to today's network. A wire-compatible port is
feasible: a D reimplementation interoperates with hyperdht 6.34 across NATs. So HoleBridge builds
one, working name **pears-go**: compact-encoding, dht-rpc, HyperDHT (announce, lookup, server with
firewall, connect, hole punching, `relayThrough`), the Noise handshake and secret-stream, UDX,
Protomux and blind-relay.

- **The Go host and relay** speak the network in-process, with no `bare` subprocess and no IPC.
  That makes the stdout guard, the engine crash policy and `--dev-bundle` unnecessary on the host.
- **The app** keeps a JS engine in Bare (since D34, HoleBridge's own bundle through
  flutter_pear_bare).
- **HoleBridge's protocol is implemented twice, once per role.** Go implements the host role and
  the relay; JS implements the app role. The shared core (key derivation, the protocol codec, the
  multiplexer with flow control and resume) exists in both. It is kept in step by:
  - shared conformance vectors (key, golden frames);
  - Go↔JS interop tests on a local testnet in CI;
  - a cross-NAT check.
- **pears-go stays wire-compatible with the hyperdht 6.x release the app engine's lockfile pins.**
  Interop CI runs against that exact version.

Turned down:
- the Go library everywhere, with the app calling Go through FFI;
- keeping `bare` on the host now and switching later;
- the plan before D31 (the host supervising the JS engine).

## D32. pears-go lives in this repo and is pure Go — Decided

Settles Q11 and Q12.

**Where it lives.** pears-go is implemented in this repository, under `pears/`. It is a set of Go
packages in the same Go module as the host. The layout:
- `go.mod` at the root;
- `pears/` for the library;
- `cmd/holebridge/` for the binary;
- `internal/` for host and relay code;
- `app/` for the Flutter app.

**Pure Go.** No cgo, no C libudx, no libuv, no JavaScript. Every Go build uses `CGO_ENABLED=0`, so
one command cross-compiles for every OS and architecture. Dependencies are the Go standard library,
`golang.org/x/crypto` and `filippo.io/edwards25519` (pure Go), plus `golang.org/x/sys`, which
`x/crypto` itself requires.

| Primitive the Holepunch stack uses | In pears-go |
|---|---|
| ChaCha20-Poly1305 (Noise) | `x/crypto/chacha20poly1305` |
| BLAKE2b, Argon2id | `x/crypto` |
| Ed25519 signatures | `crypto/ed25519` |
| Ed25519 scalar multiplication (HyperDHT's Noise curve) | `filippo.io/edwards25519` |
| libsodium `secretstream_xchacha20poly1305` | implemented in pears-go from `x/crypto`'s HChaCha20, ChaCha20 and Poly1305, checked against libsodium vectors |
| UDX | a pure-Go port of the protocol |

Turned down: cgo with libudx and libuv, and a separate repository for the library.

## D33. TCP and UDP services, both in the MVP — Decided

A host shares TCP and UDP services under one key, in the same session, from the first usable
release. UDP uses flows ([architecture.md](architecture.md#udp-services)):
- **Host side:** one socket per flow, connected to the configured target.
- **App side:** one local UDP port per service.
- **Opening:** the first datagram rides the reliable `flow` message.
- **After that:** datagrams ride unordered UDX messages on the direct and relay routes, and a
  drop-when-full ordered queue on the TCP-based LAN route.
- **Bounds:** no fragmentation (1156-byte default maximum), a 60 s idle timeout, and no resume.

Supersedes "UDP later" in D16 and the roadmap.

## D34. flutter_pear stays a faithful Pear port; HoleBridge's app engine lives here — Decided

flutter_pear is a Flutter port of the Pear (Holepunch) libraries, kept fully compatible with them.
**HoleBridge adds no features to it.** Anything HoleBridge needs that the original Pear libraries
do not have is implemented in this project.

- **The app engine** is HoleBridge's own Bare bundle in `app/engine/` (JavaScript). It is built
  from the original Holepunch libraries:
  - `hyperdht` for direct dialing with a key pair, plus `relayThrough` and the relay's default key
    pair;
  - `@hyperswarm/secret-stream`, `protomux`, `compact-encoding` and `sodium-universal`;
  - `udx-native` for unordered datagrams and the raw UDP sockets used by LAN probes and UDP
    services;
  - `bare-tcp` for local listeners.

  It holds the app role: the key, the codec, the multiplexer, resume, the LAN probe, route
  selection, sessions, TCP and UDP listeners, and the TV handoff (D36).
- **It runs through flutter_pear_bare's existing custom-worklet API,** `BareWorklet.start(bundlePath:)`,
  with its raw binary frames. HoleBridge defines its own binary IPC on those frames, so payloads
  are never base64. The app does not use flutter_pear's `Pear` class.
- **Both protocol implementations live in this repo:** Go in `pears/` and `internal/`, JS in
  `app/engine/`. They change in one commit, with the shared vectors.
- **iOS background work** (VPN mode's packet tunnel extension, D37) is built in this repo's iOS
  code, embedding Bare Kit directly. It never becomes a flutter_pear feature.

Turned down:
- adding HoleBridge features to pear-end or flutter_pear;
- a generic extension hook in flutter_pear (also a new feature);
- forking pear-end.

## D35. Keys have two halves: the user's 9 symbols and the deployment's application key — Decided

Derivation mixes a 32-byte **application key** into the Argon2id salt and the BLAKE2b role seeds
([security.md](security.md#the-application-key)). It is a **per-deployment secret**, set by
whoever deploys HoleBridge and known only to that deployment. Hosts and apps with different
application keys never find each other, even with the same 9 symbols.

- **Host and relay:** generated at install or first run (or `holebridge app-key --new`), stored as
  `app.key` (mode `0600`) in the config directory, and changeable on deployment with no rebuild.
- **Apps:** a deployer's own client build compiles it in. A store app receives it once at pairing,
  from the host's QR code or link (which carries both halves), or on a TV from a phone (D36), and
  keeps it in secure storage.
- **The repository** holds no real application key, only a fixed test value for the vectors. What
  freezes in M1 is the derivation algorithm, not any deployment's key.
- **What it gives:** without the deployment's application key, an attacker cannot test a single
  key guess. With it, guessing costs 2⁴⁵ Argon2id computations, confined to that one deployment.
- **What it costs:** the QR code and link now carry a secret, and so does any client build with
  the key compiled in. A leak means rotating the application key and re-provisioning every app.

Turned down:
- application keys compiled into clients only (no store apps, and iPhone builds need the deployer's
  own Apple account);
- provisioning at pairing only;
- one public application key for everyone, which adds separation but no strength.

## D36. A TV gets a host, application key included, from a phone over the LAN — Decided

Settles Q13. A TV has no camera to scan the host's QR code, so a phone that already holds the host
hands it over ([architecture.md](architecture.md#adding-a-host-to-a-tv-handoff)):
- **The TV** chooses **Add from phone** and shows a QR code. The code carries a one-time X25519
  public key, a one-time 16-byte secret, and the TV's LAN addresses and port. The TV's engine
  listens on that port for 5 minutes.
- **The phone** scans it, the user picks a host, and the phone's engine connects over the LAN and
  sends one sealed box (`crypto_box_seal`) to the TV's public key. The box carries the one-time
  secret, the host's name, its 9 symbols and the deployment's application key.
- **The TV** accepts only a box that opens and carries the one-time secret, adds the host, and
  closes the listener.

Only the TV can open the box, and only someone who saw the TV's screen knows the secret, so nobody
else on the network can read the key or push a host onto the TV. It lives entirely in the app (the
engine on both ends, plus the Flutter UI): no host change, no change to protocol v1, nothing in
flutter_pear.

Accepted limit: the phone and the TV must be on the same network, with device-to-device traffic
allowed (not a guest network with client isolation). A TV with no such phone needs an app built
with the key compiled in (D35).

Turned down:
- a self-built TV app as the only way in, which leaves store users with none;
- typing the application key on the TV (52 symbols with a remote).

## D37. On Android and iOS the app works like a VPN app; the network stays peer-to-peer — Decided

On phones and TVs the app works the way VPN apps such as Cloudflare WARP do. What carries the
traffic is HoleBridge's own peer-to-peer session to the host (LAN, direct or relay), not a
provider's servers ([architecture.md](architecture.md#vpn-mode-android-and-ios)).
- **One switch.** The user turns on **VPN mode**. Android's `VpnService`, or a packet tunnel
  extension on iOS, then catches traffic for a small private address range, and nothing else.
- **Every service gets an address and a name,** `<service>.<host>.internal`, plus the hostnames in
  its `origins`. The app answers DNS for those names; every other query goes to the network's
  normal DNS.
- **Packets become streams on the device.** A small user-space network stack in C turns packets
  back into TCP connections and UDP flows and hands them to the engine's one local SOCKS5 front,
  which maps each destination address to a host and service. They cross the session as ordinary
  streams and flows, so the host, protocol v1, resume and "forward only to configured targets" are
  unchanged.
- **Still a tunnel, not a mesh (D30).** Only the host's configured services get addresses. No
  device gets an address anyone else can reach, nothing is routed to a subnet, and nothing can
  reach the phone.
- **Android, in the MVP:** VPN mode replaces Keep running; the `VpnService` is the foreground
  service.
- **iOS, in M5:** the extension is Swift, embedding Bare Kit and the same engine (D34). Keys reach
  it through a keychain group shared with the app. While VPN mode is on, only the extension holds
  sessions, and the app shows its status.
- **Flutter** draws the screens and the switch; the VPN pieces are native (Kotlin, Swift) plus the
  engine.
- **The app's own browser stays outside the VPN on Android** (owner, 2026-12-23): the app is left out
  of its own VPN, and the in-app browser uses the 127.0.0.1 listeners in both modes.
- **Without VPN mode** (switched off, approval refused, or on desktop) the app works as before:
  127.0.0.1 listeners while it runs, and the in-app browser.

Costs accepted:
- it takes the device's one VPN slot, so it cannot run beside another VPN app, WARP included; the
  VPN icon shows, and the user approves it once;
- Google Play's `VpnService` policy needs a declaration (Q9);
- Apple publishes VPN apps only from developers enrolled as an organization (App Review Guideline
  5.4, Q14);
- on iOS the engine and the stack must fit the extension's memory limit (about 50 MB), proven in
  M1.

This adopts D16's approach C for phones and TVs. D16's objection that it needs "a Go network stack
plus Bare in one process" does not apply: the stack is C.

Turned down:
- **sending raw IP packets to the host,** as WARP does to Cloudflare: it needs a new message type,
  runs TCP inside the LAN route's TCP, loses byte-exact resume, and a Go network stack would break
  the dependency rule (D32);
- **VPN mode on Android after the MVP,** which builds Keep running only to replace it.

## D38. The default key stays at 9 symbols (45 bits); strong keys and a PIN come in M4 — Decided

Settles Q2. The owner accepted the recommendation on 2026-10-08, before the derivation freezes
(D28).
- **Default:** 9 symbols of Crockford Base32, 45 bits, as D3 sets. Its guessing cost is in
  [security.md](security.md#how-hard-is-a-key-to-guess). That cost applies only to someone who
  already holds the deployment's application key (D35), and it stays inside that one deployment.
- **Planned in M4:** optional 18-symbol strong keys (90 bits), for hosts that want no guessing risk,
  and a PIN per key. Both use the same alphabet and derivation as the default, so M1 freezes the
  format they need ([strong keys](security.md#the-key), [the PIN](security.md#the-pin-of-a-key)).
- **Not decided here:** scoped keys. Q10 still asks whether they join the MVP, before the M2 build.

Why: the 2⁴⁵ cost is paid per deployment, after the application key has already been leaked, and
a 9-symbol key is what a person can read aloud or type with a TV remote. Lengthening the default
would cost that usability for every user, while the strong key covers the hosts that need more.

Turned down:
- an 18-symbol default before the freeze: every key typed on a TV remote would get twice as long,
  for a risk that exists only after the application key has leaked.

## D39. The host tells the app a session came through the relay, with a handshake flag bit — Decided

Decided 2026-10-10 by the owner. It settles how the app learns the route of a session that came up on
the DHT, which D6 left open: the engine labelled every DHT session "direct", because HyperDHT does not
say on a connection whether a relay carried it. The route badge then read Direct on a relayed session,
and the relay item of the [real-network checklist](real-network-checklist.md) could not show Relay.
- **The host says so.** The host sets handshake flag bit 6 (value 64) when the connection it accepted
  was claimed through a relay pairing (pears-go `AcceptedConn.Relayed`). It knows this before it sends
  its handshake.
- **The engine reads the bit.** A session the engine opened over the DHT has the route `relay` when
  the host's handshake carries bit 6, and `direct` when it does not. On the LAN route the engine
  ignores the bit: a LAN stream is never relayed, and the host never sets it there. The route
  badge, the route events and `holebridge status` then agree.
- **Negotiated per session, like the discovery port (bit 5).** The app sets bit 6 to say it reads the
  route, and the host sets it only in the handshake it sends to an app that set it. The bit adds no
  bytes to any field, so an older peer that does not know it would read the handshake all the same.
  The rule is kept so that a handshake sent to an app that does not ask stays byte-identical to what
  it was, and one rule covers every bit the host sets on request.
- **A host older than the bit never sets it,** so a relayed session to such a host still reads Direct.
  `holebridge status` on the host shows the route the host knows.
- **It says how the session started.** A session that later moves from the relay to the direct path
  ([architecture.md](architecture.md)) keeps reading Relay, in the app and in `holebridge status`.
- **What it adds and changes:** one flag bit ([architecture.md](architecture.md#encoding)). Message
  indexes and key derivation are frozen, and this adds to them and changes neither. Go, JS and the
  shared vectors in `spec/vectors/frames.json` change in the same commit (the protocol exists twice).
- **What the app learns:** only that a relay carried this session. It never learns the relay's
  address or key from this.

Why: only the host knows whether a relay carried the stream, so asking it is accurate and needs no
guess in the app. It costs one flag bit and no new field.

Turned down:
- **The engine infers it,** for example from the remote address of the UDX stream: it needs the
  relay's address, which the engine does not hold, and it would be a guess;
- **keeping the label,** with the docs saying a relayed session shows as Direct and the checklist
  reading the route from `holebridge status` on the host: the cheapest, but the badge would be wrong
  for exactly the users who set up a relay;
- **changing HyperDHT to report it** on the connection: upstream libraries stay unchanged (D34).

## D40. The in-app browser uses the webview_flutter packages and two small HoleBridge shims — Decided

Decided 2026-10-10 by the owner, after a comparison of the Flutter team's webview_flutter packages and
flutter_inappwebview against what the browser screen needs. It settles which WebView implementation sits
behind the browser screen and its per-service storage on each platform, which D18 left to the M1 spike
result. The device spike (WebView per platform) stays open as validation, and its result can change the
constants below, not the choice of plugin.
- **Android, iOS and macOS use webview_flutter.** Exact pins (D12): webview_flutter 4.14.1,
  webview_flutter_android 4.14.1, webview_flutter_wkwebview 3.27.2 and
  webview_flutter_platform_interface 2.15.1, all BSD-3-Clause. webview_flutter_wkwebview was first pinned
  at 3.26.1 and moved to 3.27.2 (released 2026-10-20) once it was 14 days old; it carries the 3.26.2 fix
  for a crash when an authentication challenge reply cannot be resolved, which is the trust-on-first-use
  path.
- **Android: a small Kotlin shim in the app, with no fork.** It calls androidx.webkit's
  `WebViewCompat.setProfile`, so each service has its own cookies and storage, and only where the
  system WebView reports multi-profile support; elsewhere the browser uses the shared store with the
  login warning (D18). It also dispatches the tap that the TV cursor (D24) needs, which the plugin has
  no call for. androidx.webkit 1.15.0 becomes an explicit dependency of the app. The profile is set on
  the first load, before anything else; an Android 15 emulator with WebView 149 accepts it after the
  plugin's controller has set up the WebView, and refuses it once the WebView has loaded a page.
- **iOS and macOS: a shared store first, separate storage next.** The in-app browser ships on both with
  one shared store and the login warning (D18's fallback). On iOS that already keeps the tunnel alive,
  where the system browser would take the app to the background and suspend it. Separate storage then
  follows from a small patch to a vendored copy of webview_flutter_wkwebview that opens
  `WKWebsiteDataStore(forIdentifier:)`, on iOS 17+ and macOS 14+. Older systems keep the shared store.
  No code outside the plugin can set the store, because the plugin builds the WebView's configuration
  itself.
- **Windows and Linux: the system browser,** with the login warning (D18), until a separate decision on
  WebView2 for Windows (Q15). Linux has no first-party Flutter WebView.
- **What does not change.** The browser screen, trust on first use, origin mapping and the platform
  allowance for plain HTTP on 127.0.0.1 only. The plugin's callbacks map onto the screen directly:
  main-frame navigation requests, SSL errors with the leaf certificate (answered after the screen's
  decision) and load errors. The plugin reports only certificates with a recoverable problem, so a
  certificate the platform trusts never reaches the screen and is allowed without a pin check, as
  [security.md](security.md#service-certificate-trust-on-first-use) already says.
- **Unproven until a device run:** that Android accepts `setProfile` right after the plugin creates its
  WebView (the fallback is a small patch to webview_flutter_android, as for Darwin); that the TV cursor
  keeps the remote's keys with the platform view under it; and that iOS and macOS load an
  `http://127.0.0.1` address under `NSAllowsLocalNetworking` (the broader fallback, an ATS exception for
  web content, would need an owner decision).

Why: it is the only candidate that builds in this repo today and has an active upstream, and the gaps
(per-service storage and the tap) are the same in every candidate, so a plugin cannot close them.
webview_flutter documents a native handle on Android and Darwin, which keeps the Android shim small and
supported. The licences are the simplest (BSD-3-Clause, plus Apache-2.0 for androidx), with no extra
build tools. Staging gives Android, where the TV is the target, real separation at once, and gives iOS the
in-app browser straight away.

Turned down:
- **flutter_inappwebview.** Its stable release (6.1.5, October 2024) does not build with this repo's
  Android Gradle Plugin 9.1.0. The release that does (6.2.0-beta.3) is a pre-release, and its upstream
  has made no commit since February 2026. It has no per-service storage API on any platform either, and
  it is a much larger surface (5 to 7 packages, and NuGet at build time on Windows). Its real
  advantages are Windows (beta only) and richer error types, which do not decide the first release.
- **A HoleBridge WebView plugin per platform:** four native implementations that each redo the platform
  view, input, IME and focus plumbing, weeks per platform, when the first-party plugin leaves only small
  gaps.
- **The system browser everywhere:** on iOS, Safari takes the app to the background and suspends the
  tunnel, so Open could not work there.
- **Forking webview_flutter_android now:** its documented native handle is enough for the profile and the
  tap. A fork stays the fallback if the device run shows it is not.

## D41. The host is a home server; phones and TVs are only clients — Decided 2026-12-23

HoleBridge exists to reach the services on a home server without a mesh VPN, a hosted tunnel or a
port open to the internet. That fixes the roles:
- **Host:** a Linux, Windows or macOS machine, bare metal or in Docker. There is no host on Android,
  iOS or a TV, and none is planned.
- **Client:** the app, on a phone, a TV or a desktop.
- **What is tested:** a Linux, Windows or macOS host with a phone or TV client, and the same hosts with
  a desktop client. No test, spike or checklist item connects two mobile devices through a tunnel or
  puts the server on a phone.
- **On real networks the server side is always the Go host at home.** The other interop directions
  (Go to Go, a JS server with a Go client) stay as automated tests on the local testnet: they prove
  the library, and no shipped setup uses them across the internet.
- **Mobile data is a client network.** The relay case is a client on mobile data and a home server
  behind carrier NAT, not two devices on mobile data. The host stays on the home line in every run.
- **Automated first.** The NAT lab (`interop/natlab/`) runs the routes on simulated NATs, and its pass
  unblocks the release builds. The checklist on real devices is the last check before publishing.
- **Before the M2 release** a Linux, a Windows and a macOS host each pass with a phone and with a
  desktop client.

The TV handoff (D36) stays. It gives a TV the host's key from a phone over the LAN, once, and carries
no service traffic: the TV then connects to the home server itself.

## D42. The relay stays out of the first release; its code stays in the repo — Decided 2026-12-23

A relay is needed only when the networks at both ends change ports at random. In the NAT lab
(`interop/natlab/`, simulated networks, a home server and a client away, no relay) a client connected
directly when one end did that: on 8 of 8 first tries when it was the client's end, and on 6 of 8 when it
was the home's (the app tries again after 30 s). It never connected when both did. A home server behind an ordinary router is the first case.
- **Hidden, not deleted.** The app has no relay setting, `holebridge --help` and the user docs do not
  offer the relay commands, and no release check needs a relay. The Go relay, the engine's support for
  it, the protocol and their automated tests stay as they are, so it can come back without new design
  work.
- **What a user loses:** a home line behind a carrier NAT that randomizes ports, reached from mobile
  data that does too. The app then shows "Can't reach host". Connecting from another network, or at
  home over the LAN, still works.
- **D6 and D7 keep describing the relay** for the release that brings it back.

Turned down:
- deleting the code: a change across about 90 files, and as much work to bring it back;
- a public relay run by the project (Q7).

## D43. Scan QR on Android uses CameraX and ZXing, with nothing sent to Google — Decided 2026-12-23

- **Android:** a small camera view in this repo (`app/android/.../scanner/`). CameraX shows the picture and
  ZXing reads the code, both Apache-2.0 and both on the device. A TV has no camera, so Scan QR is hidden
  there (D36).
- **iOS:** a small camera view in this repo (`app/ios/Runner/QrScanner.swift`) over Apple's own reader
  (AVFoundation).
- **Desktop:** no scanner. The link is copied from the computer it was made on (**Paste link**).

Turned down:
- **mobile_scanner with Google ML Kit:** on Android, ML Kit sends usage metrics to Google (device model, app
  version, an ID per installation, timings). Pictures and codes stay on the device, but an app that exists to
  avoid a third party should not report to one. Flutter cannot leave a plugin out of one platform only, so
  using it for Apple alone would bring ML Kit back into the Android build.

## D44. Scoped keys: extra keys that open only the services they name — Decided 2026-12-23

Each scoped key has its own symbols **and its own application key**, so a guest never holds any part of the
main key, and removing their key ends their access completely. One DHT server per key, the same LAN ports,
no protocol change. A service outside the scope is answered as one that does not exist. Design:
[scoped-keys.md](designs/scoped-keys.md).

## D45. Only scoped keys expire, by the host's wall clock — Decided 2026-12-23

The host stops the key and closes its sessions within 10 s of the time. The main key never expires, so nobody
locks themselves out. The app is not told the time. Design: [expiring-keys.md](designs/expiring-keys.md).

## D46. A PIN is 8 digits drawn by the host, sent after the host proved its identity — Decided 2026-12-23

Flag bit 3 and messages 11 (`pin`) and 12 (`pinRefused`). After 5 wrong PINs the host looks at one per minute
for that key. The app stores the PIN per device. Design: [pin.md](designs/pin.md).

## D47. A host proves a permanent identity, and the app pins it on first contact — Decided 2026-12-23

Flag bit 4. The host signs each session's Noise handshake hash with a random Ed25519 key that no HoleBridge key
reveals. A pinned app refuses another identity, or none. Design:
[identity-pinning.md](designs/identity-pinning.md).

## D48. Strong keys have 18 symbols; 9 stays the default — Decided 2026-12-23

Same alphabet and derivation, so existing keys and vectors stay as they are. Design:
[strong-keys.md](designs/strong-keys.md).

## D49. A share draws its own application key — Decided 2026-12-23

The link of `holebridge share` goes to guests. With the deployment's application key in it, each guest would keep half of
every key of the deployment after the share ended. So a share draws a random one that dies with it, as a scoped key has
its own (D44). The cost: the 9 symbols alone do not open a share, not even on the owner's devices.

## D50. The domain is `holebridge.loable.tech` — Decided 2026-12-24

It serves the install script, the key link page and the docs, as static files only. It is a subdomain of a domain the
owner has, so there is nothing to register or renew for the project alone. The app IDs are the domain written backwards,
`tech.loable.holebridge`, on every platform, and can never change after the first store release. A key link is 107
characters long with a 9-symbol key.

It is hosted as static files on Cloudflare (`site/wrangler.jsonc`), deployed by hand, because GitHub Actions run only
for a release. Cloudflare must send the pages unchanged: features of the domain's zone, such as the Zaraz tag manager,
add scripts to a page and loosen its Content-Security-Policy for them, and such a script can read the address with the
key in it. A configuration rule switches Zaraz off for this host name, and `Cache-Control: no-transform` in
`site/_headers` keeps the bot detection script out.

## Open questions

| # | Question | Recommendation | Settled by |
|---|---|---|---|
| Q1 | Argon2id cost: which is the slowest device HoleBridge must run on? | Benchmark on the slowest Android TV box we support; highest cost under ~1 s there | M1, owner names the devices |
| Q2 | Is a 45-bit key acceptable as the default, given its guessing cost for anyone who has the deployment's application key ([security.md](security.md#how-hard-is-a-key-to-guess))? | **Settled (D38):** yes, 9 symbols by default; 18-symbol strong keys and a PIN in M4 | Owner, 2026-10-08 |
| Q3 | Does iOS VPN mode (D37) join the MVP instead of waiting for M5? | **Settled:** no, it stays in M5. The first release has VPN mode on Android only | Owner, 2026-12-23 |
| Q4 | Apple TV, and Android TVs older than Android 10 (including Fire OS 7)? | Not planned: no official Flutter tvOS support; flutter_pear_bare needs Android 10+ | Owner |
| Q5 | A headless client in the Go binary (`holebridge connect`) for servers and scripts? | pears-go already has the transport, but the app role would need a Go implementation too; add when asked | Owner |
| Q6 | Several relay servers sharing one relay key, for redundancy? | Test with the relay work | M2 |
| Q7 | Should the project run a public relay? | **Settled:** no public relay: cost, abuse and a party in the middle. Relays are owner-run (D7), and out of the first release (D42) | Owner, 2026-12-23 |
| Q8 | Which domain hosts the install script, the key link page and the docs? | **Settled (D50):** `holebridge.loable.tech`, static hosting only | Owner, 2026-12-24 |
| Q9 | Will Play accept HoleBridge under its `VpnService` policy (D37)? | Declare it early; if refused, ship VPN mode in the GitHub Releases APK only | M2 |
| Q10 | Do scoped keys join the MVP as its minimum access-control floor? | **Settled:** yes, and with them expiring keys, host identity, PIN and strong keys (D44 to D48): all of M4 ships in the first release | Owner, 2026-12-23 |
| Q11 | Where does pears-go live? | **Settled (D32):** in this repo | Owner, 2026-10-08 |
| Q12 | UDX in pure Go or through cgo? | **Settled (D32):** pure Go, no cgo | Owner, 2026-10-08 |
| Q13 | How does a store app on a TV (no camera) get the application key? | **Settled (D36):** a handoff from a phone that already holds the host, over the LAN | Owner, 2026-10-08 |
| Q14 | Is the Apple developer account enrolled as an organization? Apple publishes VPN apps only from organizations (App Review Guideline 5.4, D37). | **Settled:** yes, the account is an organization | Owner, 2026-12-23 |
| Q15 | How does Windows get the in-app browser? D40 leaves it on the system browser. No Windows WebView package offers navigation interception, a certificate answer and per-service profiles together. | **Settled for the first release:** the system browser, with the login warning. A WebView2 plugin is looked at again after it | Owner, 2026-12-23 |
