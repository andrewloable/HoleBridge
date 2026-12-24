// The engine entry (docs/architecture.md, "App engine IPC"; spec/ipc.md): every request of spec/ipc.md, run by the module
// that does the work. index.js wires the Bare IPC frames to it.
//
// createEngine({ send, testnetBootstrap, socketFactory, clock, dnsSocketFactory, localAddresses }) builds the modules and
// registers the requests. send(frame) takes one encoded frame (a Buffer) for the IPC channel. testnetBootstrap, when set,
// is the bootstrap of the DHT the engine makes; the tests pass a hyperdht testnet's, and the app passes none.
// socketFactory() returns the udx-native UDP socket a LAN search uses, and clock is { setTimeout, clearTimeout } for every
// timer the engine runs; the tests pass fakes for both, and the app passes neither. dnsSocketFactory() returns the UDP
// socket the VPN DNS forwards a query on (lib/vpn-dns.js); the default is the real UDP socket, and only a test passes one,
// to reach a resolver it runs on loopback. localAddresses() returns this device's IPv4 addresses for the LAN search and the
// handoff listener; the default is the non-internal IPv4 addresses of the network interfaces, and only a test passes one,
// to listen on loopback.
//
// Returns { receive(frame), close() }:
// - receive(frame) takes one frame from Dart, runs its request and resolves once its reply has been sent. A frame that
//   does not decode, or names no request, sends an HB-IPC-DESYNC error event (lib/ipc.js createServer).
// - close() ends every session, listener, UDP socket, VPN front and handoff listener, and destroys the DHT. A request
//   that arrives after close() is answered HB-ENGINE-DOWN.
//
// Every request is checked here before a module sees it. A request that fails with an error that has no HB code is
// answered HB-USAGE with a fixed detail: the error's text can name an address or a key, so it never reaches the app.
// Nothing in this file logs a key, an application key, a payload, an address, an origin a host listed or a DNS name
// (docs/security.md, rules for implementers).
//
// LAN search: a connect whose lan block has a LAN port and a discovery port (lan.discoveryPort, docs/cli.md; spec/ipc.md)
// first probes the block's addresses on that UDP port (lib/lan-probe.js findHost), and the route is lan when the probe finds
// the host. A block without a discovery port (0, unknown) or without a LAN port searches the DHT only. Each later
// handshake's LAN block that passes the checks replaces the one the next search uses (the lan event).

const b4a = require('b4a')
const UDX = require('udx-native')
const EventEmitter = require('bare-events')
const ipc = require('./ipc.js')
const keys = require('./keys.js')
const { KIND, REJECT } = require('./protocol.js')
const { createLogger } = require('./log.js')
const { Sessions } = require('./sessions.js')
const { RouteManager } = require('./routes.js')
const { Listeners } = require('./listeners.js')
const { UdpServices } = require('./udp.js')
const { connectDirect } = require('./connect.js')
const { connectLan } = require('./lan-session.js')
const { createDht } = require('./relay.js')
const handoff = require('./handoff.js')
const { findHost, createStop } = require('./lan-probe.js')
const { VpnFront } = require('./vpn-front.js')
const { VpnDns, hostnameOf } = require('./vpn-dns.js')
const { HeldDatagrams } = require('./hold.js')

// The wire numbers of spec/ipc.md mapped to the names the modules use: a service kind to 'tcp' or 'udp' (lib/listeners.js,
// lib/udp.js), and a reject code to its HB- code (spec/ipc.md, point 8).
const KIND_NAME = Object.fromEntries(Object.entries(KIND).map(([name, n]) => [n, name]))
const REJECT_CODE = {
  [REJECT.unknownService]: 'HB-UNKNOWN-SERVICE',
  [REJECT.limitReached]: 'HB-LIMIT-REACHED',
  [REJECT.targetRefused]: 'HB-TARGET-REFUSED',
  [REJECT.targetTimedOut]: 'HB-TARGET-TIMEOUT'
}

// REJECT_REASON is the reason text of a reject event and of its HB error: one fixed text per wire code, the same as the
// Go host sends. The host's own text is never used (spec/ipc.md, rules for strings).
const REJECT_REASON = {
  [REJECT.unknownService]: 'unknown service',
  [REJECT.limitReached]: 'limit reached',
  [REJECT.targetRefused]: 'target refused the connection',
  [REJECT.targetTimedOut]: 'target did not answer in time'
}

// The VPN address range (spec/ipc.md, point 7), and the one address that is DNS and never a service.
// An octet is 0, or 1 to 3 digits with no leading zero, and at most 255 (isIPv4 checks the value). A leading zero would
// make a string the front and the DNS read differently, so "198.18.00.2" is refused.
const VPN_RANGE = /^198\.18\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})$/
const VPN_DNS = '198.18.0.1'
const IPV4 = /^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})$/
const BINDS = ['127.0.0.1', '0.0.0.0']
const LAN_ADDRESSES = 16 // the most LAN addresses the app keeps from one host's LAN block
const SERVICE_CAP = 64 // the most services the app binds for one host (docs/architecture.md, Limits)
// ValidServiceName (docs/cli.md, Service names): 1 to 32 characters, lowercase letters, digits and dash, starting with a
// letter or digit. The Go host checks the same rule in internal/config.
const SERVICE_NAME = /^[a-z0-9][a-z0-9-]{0,31}$/

function noop() {}

function hbError(code, reason) {
  return Object.assign(new Error(`${code}: ${reason}`), { name: 'HbError', code, reason })
}

function usage(reason) {
  return hbError('HB-USAGE', reason)
}

function isHbError(err) {
  return Boolean(err) && typeof err.code === 'string' && err.code.startsWith('HB-')
}

// reasonOf is the reason an HB error carries, as text. An error without one has an empty reason.
function reasonOf(err) {
  return err && typeof err.reason === 'string' ? err.reason : ''
}

function isIPv4(address) {
  const m = IPV4.exec(address)
  return m !== null && m.slice(1).every((octet) => Number(octet) <= 255)
}

function checkPort(port, what) {
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw usage(`${what} is not a port`)
}

// checkDiscoveryPort checks connect's lan.discoveryPort: 0 means unknown, and any other value must be a UDP
// port, 1 to 65535. It is exported for the tests: the IPC cannot carry -1, and carries 1.5 as 1 (compact-encoding),
// so no frame reaches it.
function checkDiscoveryPort(port) {
  if (port !== 0 && (!Number.isInteger(port) || port < 1 || port > 65535)) {
    throw usage('the LAN discovery port is not a port')
  }
}

// keptServices(services) is the services of a handshake the app uses: an entry whose name fails SERVICE_NAME is dropped,
// and of the rest only the first SERVICE_CAP, in the host's order. dropped is true when an entry was left out.
function keptServices(services) {
  const kept = []
  let dropped = false
  for (const service of services) {
    if (kept.length === SERVICE_CAP || typeof service.name !== 'string' || !SERVICE_NAME.test(service.name)) {
      dropped = true
      continue
    }
    kept.push(service)
  }
  return { kept, dropped }
}

// hostLabel is the label a host has in VPN names (spec/ipc.md, point 7): the host name lowercased, each run of other
// characters one dash, and the dashes trimmed at the ends.
function hostLabel(host) {
  return host.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '')
}

// vpnName is the name of a service on a host, as the VPN DNS answers it: <service>.<host label>.internal.
function vpnName(service, host) {
  return `${service}.${hostLabel(host)}.internal`.toLowerCase()
}

// turns() returns run(fn), which runs fn after every earlier run has finished, so two calls of one family never interleave.
function turns() {
  let last = Promise.resolve()
  return (fn) => {
    const run = last.then(fn)
    last = run.catch(noop)
    return run
  }
}

async function destroyDht(dht) {
  try {
    await dht.destroy()
  } catch {
    // already destroyed
  }
}

async function closeQuietly(socket) {
  try {
    await socket.close()
  } catch {
    // already closed or never bound
  }
}

function createEngine({
  send,
  testnetBootstrap,
  socketFactory,
  clock: fakeClock,
  dnsSocketFactory,
  localAddresses: fakeAddresses
} = {}) {
  const log = createLogger()
  const udx = new UDX()
  const clock = fakeClock || { setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (id) => clearTimeout(id) }
  const newLanSocket = socketFactory || (() => udx.createSocket())
  const hosts = new Map() // host name -> the host's state (newHost)
  const vpnTurn = turns()
  const handoffTurn = turns()
  let relay = null // { key, appKey } of the relay, or null for none
  let dht = null // the DHT the engine dials with, once made
  let bootstrap = testnetBootstrap // the DHT's bootstrap nodes: undefined for the public DHT, or a testnet's
  let making = null // the promise of the DHT being made, so that two requests make one
  let front = null // the VPN front, or null
  let hand = null // the TV's handoff listener, or null
  let closed = false

  const localAddresses = fakeAddresses || (() =>
    udx
      .networkInterfaces()
      .filter((i) => i.family === 4 && !i.internal)
      .map((i) => i.host))

  // getDht() resolves to the engine's DHT, making it on first use with the relay key in force. A DHT that lands after
  // close() is destroyed and the caller is refused. A DHT that a relay request replaced while it was made is destroyed,
  // and the caller gets the engine's current DHT, the one the relay request made: the engine is running, so this is not
  // an engine failure.
  function getDht() {
    if (dht !== null) return Promise.resolve(dht)
    if (making === null) {
      const pending = createDht({
        bootstrap,
        relayKey: relay ? relay.key : undefined,
        appKey: relay ? relay.appKey : undefined
      }).then((made) => {
        if (closed) {
          return destroyDht(made).then(() => {
            throw hbError('HB-ENGINE-DOWN', 'the DHT was replaced while it was made')
          })
        }
        if (making !== pending) {
          return destroyDht(made).then(() => dht)
        }
        making = null
        dht = made
        return made
      })
      making = pending
    }
    return making
  }

  function natView() {
    return {
      host: dht && dht.host ? dht.host : '',
      port: dht && dht.port ? dht.port : 0,
      firewalled: Boolean(dht && dht.firewalled),
      randomized: Boolean(dht && dht.randomized)
    }
  }

  // lanSearch(h) is one LAN search of a host (lib/lan-probe.js findHost). The probe goes to the discovery port of the host's
  // lan block (connect's, or the latest handshake's), at the addresses that block lists. A block with no LAN port or no
  // discovery port (0 means unknown) is not searched: the result is null. The LAN key is derived from the host's key and
  // is never logged. Each search is kept in h.searches until it ends, so closeHost can stop it and wait for its sockets.
  async function lanSearch(h) {
    if (h.closed) return null
    const { addresses, port, discoveryPort } = h.lan
    if (port === 0 || discoveryPort === 0) return null
    const search = { stop: createStop(), done: null }
    h.searches.add(search)
    search.done = (async () => {
      const { lan: lanKey } = await keys.derive(h.key, h.appKey)
      if (search.stop.stopped) return null
      return findHost({
        lanKey,
        lastKnown: addresses,
        localAddresses: localAddresses(),
        port: discoveryPort,
        socketFactory: newLanSocket,
        timers: clock,
        stop: search.stop
      })
    })()
    try {
      return await search.done
    } finally {
      h.searches.delete(search)
    }
  }

  // routeManagerFor(host) is the RouteManager of a host, called by Sessions when the host needs a search.
  function routeManagerFor(host) {
    const h = hosts.get(host)
    if (h === undefined) throw usage('the host is not connected')
    const manager = new RouteManager({
      findLan: () => lanSearch(h),
      connectLan: ({ address, port }) => connectLan({ address, port, key: h.key, appKey: h.appKey, identity: h.identity, pin: h.pin }),
      connectDht: async () =>
        connectDirect({
          dht: await getDht(),
          key: h.key,
          appKey: h.appKey,
          relayKey: relay ? relay.key : undefined,
          identity: h.identity,
          pin: h.pin
        }),
      localAddresses,
      clock
    })
    manager.on('route', (state, session) => {
      h.route = state
      emit('route', { host, route: state })
      if (session && session.identity !== '' && h.identity === '') {
        // First contact: the host is held to this identity from now on, and the app remembers it.
        h.identity = session.identity
        emit('identity', { host, identity: h.identity, trusted: true })
      }
      if (state === 'unreachable') askApp(host, manager.lastError)
      if (session) bind(h, session).catch((err) => log.warn('the services could not be bound', { code: err.code }))
    })
    return manager
  }

  // askApp tells the app about a refusal that only the user can settle: a server with another identity, or a PIN.
  function askApp(host, error) {
    if (error.code === 'HB-IDENTITY-CHANGED') emit('identity', { host, identity: error.identity, trusted: false })
    if (error.code === 'HB-PIN-REQUIRED') emit('pin', { host, wrong: false, wait: 0 })
    if (error.code === 'HB-PIN-WRONG') emit('pin', { host, wrong: true, wait: error.wait })
  }

  const sessions = new Sessions({ clock, routeManagerFor })

  sessions.on('session', ({ host, up }) => {
    const h = hosts.get(host)
    if (h !== undefined) {
      h.up = up
      if (!up) {
        dropUdp(h)
        restartBytes(h)
      }
    }
    emit('session', { host, up })
  })
  // The LAN block the host sent is checked before the app keeps it: the app sends it back in every connect, and connect
  // refuses a block with a bad address or port, so every later connect of that host would fail. Only the IPv4 addresses
  // are kept (at most LAN_ADDRESSES of them), and the event goes out only when one is left and the port is usable.
  // The discovery port is sent as 1 to 65535, or 0 (unknown) when the handshake has none or it is out of range.
  // A block that passes the checks also replaces the host's lan block, so the next LAN search of the host uses it
  // without a new connect (lanSearch). The block of connect is only the first one.
  sessions.on('lan', ({ host, addresses, port, discoveryPort }) => {
    if (!Number.isInteger(port) || port < 1 || port > 65535) return
    const kept = addresses.filter(isIPv4).slice(0, LAN_ADDRESSES)
    const probe = Number.isInteger(discoveryPort) && discoveryPort >= 1 && discoveryPort <= 65535 ? discoveryPort : 0
    if (kept.length === 0) return
    const h = hosts.get(host)
    if (h !== undefined) h.lan = { addresses: kept, port, discoveryPort: probe }
    emit('lan', { host, addresses: kept, port, discoveryPort: probe })
  })

  function newHost({ host, key, appKey, identity, pin, bindAddress, remembered, lan }) {
    const h = {
      host,
      key,
      appKey,
      identity, // the host's identity: connect's, or the first one it proved; '' for none (lib/identity.js)
      pin, // the key's PIN, '' for none: a secret, never logged
      bindAddress,
      remembered, // service -> port: the ports the app saved, then the ports bound
      lan, // { addresses, port, discoveryPort }: connect's lan block, replaced by each later handshake's (the lan event)
      searches: new Set(), // the LAN searches running for the host, each { stop, done } (lanSearch, closeHost)
      listeners: null,
      udp: null, // the UdpServices of the session that is up, or null
      slots: new Map(), // UDP port -> slot (portSocket): a port stays bound for the life of the host
      udpPorts: {}, // service -> the UDP port bound for it
      services: [], // names of the host's services, from its last session
      origins: new Map(), // service -> the origins the host listed for it, from its last session
      streams: 0, // open streams on the host
      bytes: { in: 0, out: 0 }, // payload of the UDP flows and of the streams that ended, since the session came up (bytesOf)
      live: new Map(), // open stream -> { in, out }: its received and sent counts when the session came up or it opened
      up: false,
      route: '', // the last route state the manager reported
      bound: null, // { session, result } of the last binding
      listed: null, // { services, ports } as the last services event had them
      ready: null, // settles once a host this one replaces has let go of its local ports
      closed: false,
      waking: false,
      limitLogged: false // HB-LIMIT-REACHED is logged once for the host, not once per session
    }
    h.listeners = new Listeners({ open: (service) => openStream(h, service), bind: bindAddress })
    return h
  }

  function need(host) {
    const h = hosts.get(host)
    if (h === undefined) throw usage('the host is not connected')
    return h
  }

  // openStream opens a stream on the host's session and counts it until it closes. A refusal by the host is a reject
  // event with its code; any other failure with an HB code is an error event. The error that goes out is an HB error.
  async function openStream(h, service) {
    let stream
    try {
      stream = await sessions.open(h.host, service)
    } catch (err) {
      throw reportOpenFailure(h, service, err)
    }
    h.streams++
    h.live.set(stream, { in: stream.received, out: stream.sent })
    stream.on('close', () => {
      h.streams--
      endStream(h, stream)
    })
    return stream
  }

  // The payload counts of a stream are the mux's own: received is the bytes the host sent to it and sent the bytes it
  // sent to the host, both without framing (lib/mux.js). A stream's counts are taken from its baseline, so a stream that a
  // new session takes over counts from there.
  function endStream(h, stream) {
    const base = h.live.get(stream)
    h.live.delete(stream)
    h.bytes.in += stream.received - base.in
    h.bytes.out += stream.sent - base.out
  }

  // restartBytes starts the host's totals again when its session goes down, so the next session counts from zero. A stream
  // still open through the drop has its baseline moved to now.
  function restartBytes(h) {
    h.bytes.in = 0
    h.bytes.out = 0
    for (const stream of h.live.keys()) h.live.set(stream, { in: stream.received, out: stream.sent })
  }

  // bytesOf(h) is the payload the host's session has moved since it came up: the totals of the ended streams and the UDP
  // flows, and the counts of the open streams since their baselines.
  function bytesOf(h) {
    let inBytes = h.bytes.in
    let outBytes = h.bytes.out
    for (const [stream, base] of h.live) {
      inBytes += stream.received - base.in
      outBytes += stream.sent - base.out
    }
    return { in: inBytes, out: outBytes }
  }

  function reportOpenFailure(h, service, err) {
    if (err && REJECT_CODE[err.code] !== undefined) {
      const code = REJECT_CODE[err.code]
      const reason = REJECT_REASON[err.code]
      emit('reject', { host: h.host, service, code, reason })
      return hbError(code, reason)
    }
    if (isHbError(err)) {
      emit('error', { code: err.code, detail: reasonOf(err) })
      return err
    }
    return err // no code to report: the connection just ends
  }

  // bind(h, session) binds the host's services for a session, once per session (see bindServices). It also applies each
  // services push of the session (protocol message 8, after a host reload) once the binding before it has finished: a
  // push of a session that is no longer the host's is ignored, and a failure is logged by its code only.
  function bind(h, session) {
    if (h.bound !== null && h.bound.session === session) return h.bound.result
    const result = bindServices(h, session, session.services, true)
    const bound = { session, result }
    h.bound = bound
    // pushes runs the pushes one after another, after the handshake's binding; result stays that binding's.
    let pushes = result.catch(() => {})
    session.on('services', (list) => {
      if (h.closed || h.bound !== bound) return
      pushes = pushes
        .then(() => (h.closed || h.bound !== bound ? null : bindServices(h, session, list, false)))
        .catch((err) => log.warn('a services push could not be applied', { code: err.code }))
    })
    return result
  }

  // bindServices makes the TCP listeners and the UDP ports of a list of a session's services, and emits the services
  // event. fresh is true for the handshake's list: the services of the previous session lose their UdpServices, and
  // their flows end; their ports stay bound (portSocket). A push (fresh false) updates the session's UdpServices, so the
  // flows of an unchanged UDP service go on.
  async function bindServices(h, session, services, fresh) {
    if (h.closed) throw usage('the host was closed')
    // The host's services are checked here, before anything is bound: a bad name or a service past SERVICE_CAP is
    // left out. The log names no service, only the code.
    const { kept, dropped } = keptServices(services)
    if (dropped && !h.limitLogged) {
      h.limitLogged = true
      log.warn('services were left out: a bad name, or more than the limit', { code: 'HB-LIMIT-REACHED' })
    }
    const listed = kept.map(({ name, kind, port }) => ({ name, kind: KIND_NAME[kind] || 'unknown', port }))
    // wire is the list the connect reply and the services event carry: each service's name, kind, port hint and the
    // origins the host listed, capped as spec/ipc.md, Encoding says. Nothing here logs the origins.
    const wire = kept.map(({ name, kind, port, origins }) => ({
      name,
      kind,
      portHint: port,
      origins: ipc.wireOrigins(origins)
    }))
    h.services = wire.map((s) => s.name)
    h.origins = new Map(wire.map((s) => [s.name, s.origins]))
    const tcp = await h.listeners.set(listed, h.remembered)
    if (h.closed) throw usage('the host was closed')
    if (fresh || h.udp === null) {
      dropUdp(h)
      h.udp = new UdpServices({
        session,
        bind: h.bindAddress,
        clock,
        log,
        createSocket: () => portSocket(h),
        bytes: h.bytes
      })
    }
    const udpPorts = h.udp.set(listed, h.remembered)
    h.udpPorts = udpPorts
    const pruned = closeSlotsExcept(h, Object.values(udpPorts))
    for (const slot of h.slots.values()) deliverHeld(slot)
    Object.assign(h.remembered, tcp, udpPorts)
    await pruned
    const ports = []
    for (const { name } of listed) {
      const port = tcp[name] !== undefined ? tcp[name] : udpPorts[name]
      if (port !== undefined) ports.push({ service: name, port })
    }
    h.listed = { services: wire, ports }
    emit('services', { host: h.host, list: wire, ports })
    return { route: session.route, services: wire, ports }
  }

  function dropUdp(h) {
    if (h.udp === null) return
    const udp = h.udp
    h.udp = null
    udp.close()
  }

  // portSocket(h) is the socket UdpServices takes for one UDP service. It is a view of the port's slot, which stays bound
  // for the life of the host, so a datagram that arrives while no session is up is held for the next one.
  function portSocket(h) {
    let slot = null
    let target = null
    return {
      bind(port, address) {
        slot = slotAt(h, port, address)
        slot.claimed = true
      },
      address: () => slot.socket.address(),
      trySend: (payload, port, address) => slot.socket.trySend(payload, port, address),
      on(event, fn) {
        if (event === 'message') {
          target = fn
          slot.target = fn
        }
        return this
      },
      close() {
        if (slot !== null) {
          if (slot.target === target) slot.target = null
          slot.claimed = false
        }
        return Promise.resolve()
      }
    }
  }

  // slotAt returns the slot bound to port, reusing the slot of an earlier binding, or binds a new one. A port that another
  // service holds now fails, so UdpServices tries its next choice.
  function slotAt(h, port, address) {
    const known = port !== 0 ? h.slots.get(port) : undefined
    if (known !== undefined) {
      if (known.claimed) throw new Error('the UDP port is held by another service')
      return known
    }
    const socket = udx.createSocket()
    socket.on('error', noop)
    try {
      socket.bind(port, address)
    } catch (err) {
      closeQuietly(socket)
      throw err
    }
    const slot = { socket, port: socket.address().port, claimed: false, target: null, held: new HeldDatagrams() }
    socket.on('message', (payload, from) => onDatagram(h, slot, payload, from))
    h.slots.set(slot.port, slot)
    return slot
  }

  function onDatagram(h, slot, payload, from) {
    if (slot.target !== null) {
      slot.target(payload, from)
      return
    }
    slot.held.push(payload, from) // a datagram the buffer refuses is dropped (lib/hold.js)
    wake(h)
  }

  // deliverHeld sends the datagrams that waited for a session, in order, to the port's UdpServices.
  function deliverHeld(slot) {
    if (slot.target === null || slot.held.size === 0) return
    for (const { payload, from } of slot.held.take()) slot.target(payload, from)
  }

  // wake starts the host's session for held datagrams. ensure() waits for a session, and one wait is enough per host.
  function wake(h) {
    if (h.waking || h.closed) return
    h.waking = true
    sessions.ensure(h.host).then(noop, noop).then(() => {
      h.waking = false
    })
  }

  function closeSlot(slot) {
    slot.target = null
    slot.held.clear()
    return closeQuietly(slot.socket)
  }

  function closeSlotsExcept(h, keep) {
    const closing = []
    for (const [port, slot] of [...h.slots]) {
      if (keep.includes(port)) continue
      h.slots.delete(port)
      closing.push(closeSlot(slot))
    }
    return Promise.all(closing)
  }

  // closeHost ends a host: its session and manager, its listeners and its UDP ports. It marks the host closed first, so
  // no bind or wake runs for it afterwards. Its LAN searches are stopped, and closeHost waits until each has closed its
  // sockets, so no probe leaves after close.
  async function closeHost(h) {
    h.closed = true
    const searching = [...h.searches]
    for (const search of searching) search.stop.stop()
    sessions.close(h.host)
    dropUdp(h)
    const slots = [...h.slots.values()]
    h.slots.clear()
    await Promise.all([
      h.listeners.close(),
      ...slots.map(closeSlot),
      ...searching.map((search) => search.done.catch(noop))
    ])
  }

  // flowFor(h, service) is the flow handle the VPN front takes for a UDP association (lib/vpn-front.js): one local socket
  // aimed at the service's port. Its datagrams take the same path as a local app's, so a datagram waits for a session like
  // any other.
  function flowFor(h, service) {
    const port = h.udpPorts[service]
    if (!port) throw usage('the service has no UDP port')
    const socket = udx.createSocket()
    socket.on('error', noop)
    try {
      socket.bind(0, '127.0.0.1')
    } catch (err) {
      closeQuietly(socket)
      throw err
    }
    const handle = new EventEmitter()
    let open = true
    socket.on('message', (payload) => handle.emit('message', b4a.from(payload)))
    handle.send = (payload) => {
      if (open) socket.trySend(payload, port, '127.0.0.1')
    }
    handle.close = () => {
      if (!open) return Promise.resolve()
      open = false
      return closeQuietly(socket)
    }
    return handle
  }

  // planVpn checks a vpn.start request. It returns the front's address map, the names its DNS answers (each service's
  // own, and the hostnames of its origins), and the addresses the vpn event carries. A host without a connect, a service
  // that a reached host does not share, an address outside the VPN range, or a name or address given twice fails with
  // HB-USAGE or HB-UNKNOWN-SERVICE.
  function planVpn(services, dnsUpstream) {
    for (const address of dnsUpstream) {
      const [, ip, port = '53'] = /^([\d.]+)(?::([1-9]\d{0,4}))?$/.exec(address) || []
      if (!ip || !isIPv4(ip) || Number(port) > 65535) throw usage('a DNS server is not an IPv4 address, or one with a port')
    }
    const byAddress = {}
    const names = {}
    const list = []
    for (const s of services) {
      checkPort(s.port, 'a service port')
      if (!VPN_RANGE.test(s.address) || !isIPv4(s.address) || s.address === VPN_DNS) {
        throw usage('a VPN address is not a service address in 198.18.0.0/16')
      }
      const h = need(s.host)
      if (hostLabel(s.host) === '') throw usage('the host name has no letters or digits')
      // The services of a host that was never reached are the app's from before: the host refuses one it no longer has.
      if (h.bound !== null && !h.services.includes(s.service)) throw hbError('HB-UNKNOWN-SERVICE', 'the host has no service with this name')
      const name = vpnName(s.service, s.host)
      if (byAddress[s.address] !== undefined || names[name] !== undefined) {
        throw usage('a VPN address or name is given twice')
      }
      byAddress[s.address] = { host: s.host, service: s.service }
      names[name] = s.address
      list.push({ host: s.host, service: s.service, address: s.address, name })
    }
    // A service's own name comes before an origin, and the first service that lists a hostname keeps it.
    for (const s of services) {
      for (const origin of need(s.host).origins.get(s.service) ?? []) {
        const hostname = hostnameOf(origin)
        if (hostname !== '' && !isIPv4(hostname) && !Object.hasOwn(names, hostname)) names[hostname] = s.address
      }
    }
    return { byAddress, names, list }
  }

  async function stopFront() {
    const current = front
    front = null
    if (current !== null) await current.close()
  }

  function stopHandoff() {
    const current = hand
    hand = null
    if (current !== null) current.cancel()
  }

  function emit(name, body) {
    server.emit(name, body)
  }

  // request wraps a handler. A closed engine answers HB-ENGINE-DOWN. An error with no HB code becomes HB-USAGE, and its
  // text is not sent or logged, only the request's name.
  function request(name, run) {
    return async (body) => {
      if (closed) throw hbError('HB-ENGINE-DOWN', 'the engine is closed')
      try {
        return await run(body)
      } catch (err) {
        if (isHbError(err)) throw err
        log.error('a request failed', { request: name })
        throw usage('the request could not be done')
      }
    }
  }

  async function connect(body) {
    const host = body.host
    if (host === '') throw usage('the host name is empty')
    const old = hosts.get(host)
    if (old !== undefined && !sessions.stopped(host)) {
      // The app was closed and opened again while VPN mode kept this engine running: it connects the hosts it has, and
      // gets the state of the one that is here.
      const same = old.key === body.key && b4a.equals(old.appKey, body.appKey) && old.bindAddress === body.bind
      if (!same) throw usage('the host is already connected')
      return attach(old)
    }
    keys.normalize(body.key)
    if (!/^([0-9a-f]{64})?$/.test(body.identity)) throw usage('the identity is not 64 hex digits')
    if (!BINDS.includes(body.bind)) throw usage('bind is neither 127.0.0.1 nor 0.0.0.0')
    for (const p of body.ports) checkPort(p.port, 'a saved port')
    checkPort(body.lan.port, 'the LAN port')
    checkDiscoveryPort(body.lan.discoveryPort ?? 0)
    for (const address of body.lan.addresses) {
      if (!isIPv4(address)) throw usage('a LAN address is not an IPv4 address')
    }
    const remembered = {}
    for (const p of body.ports) {
      if (p.port > 0) remembered[p.service] = p.port
    }
    const lan = { addresses: body.lan.addresses, port: body.lan.port, discoveryPort: body.lan.discoveryPort ?? 0 }
    const h = newHost({
      host,
      key: body.key,
      appKey: body.appKey,
      identity: body.identity,
      pin: body.pin,
      bindAddress: body.bind,
      remembered,
      lan
    })
    hosts.set(host, h)
    // The search of old stopped on a final error (lib/routes.js). Once old has let go of its local ports, the ensure() below starts
    // a new route manager.
    h.ready = old === undefined ? Promise.resolve() : closeHost(old).catch(noop)
    return attach(h)
  }

  // attach makes sure the registered host h has a session, and resolves with the connect reply.
  async function attach(h) {
    const host = h.host
    await h.ready
    if (h.closed) throw usage('the host was closed')
    // The reply comes when a route is chosen. A failed search keeps the host registered: it retries until close.
    let session
    try {
      session = await sessions.ensure(host)
    } catch (err) {
      if (h.closed) throw usage('the host was closed')
      throw err
    }
    try {
      const { route } = await bind(h, session)
      if (h.closed) throw usage('the host was closed')
      return { route, ...h.listed }
    } catch (err) {
      if (h.closed) throw err
      // The session is up but its ports are not: the host is dropped, so the app can show the fault and try again.
      hosts.delete(host)
      await closeHost(h)
      throw usage('a local port could not be bound')
    }
  }

  async function close({ host }) {
    const h = hosts.get(host)
    if (h === undefined) return
    hosts.delete(host)
    await closeHost(h)
  }

  function status({ host }) {
    const h = need(host)
    // The bytes count from the session that is up, and are 0 while none is (spec/ipc.md, status).
    const bytes = h.up ? bytesOf(h) : { in: 0, out: 0 }
    emit('status', {
      host,
      route: h.up || h.route === 'looking' || h.route === 'unreachable' ? h.route : '',
      sessions: h.up ? 1 : 0,
      streams: h.streams,
      flows: h.udp === null ? 0 : h.udp.flowCount,
      bytesIn: bytes.in,
      bytesOut: bytes.out,
      nat: natView()
    })
  }

  async function relayRequest({ key, appKey }) {
    const next = key === '' ? null : { key, appKey }
    const made = await createDht({
      bootstrap,
      relayKey: next ? next.key : undefined,
      appKey: next ? next.appKey : undefined
    })
    if (closed) {
      await destroyDht(made)
      throw hbError('HB-ENGINE-DOWN', 'the engine is closed')
    }
    const old = dht
    relay = next
    dht = made
    making = null
    if (old !== null) await destroyDht(old)
  }

  async function handoffListen() {
    const addresses = localAddresses()
    if (addresses.length === 0) throw hbError('HB-HANDOFF-UNREACHABLE', 'no LAN address to listen on')
    stopHandoff()
    const current = await handoff.listen({ addresses, clock })
    hand = current
    current.received.then(
      ({ name, key, appKey }) => {
        if (hand !== current) return
        hand = null
        emit('handoff.received', { name, key, appKey })
      },
      (err) => {
        if (hand !== current) return
        hand = null
        emit('error', { code: err.code, detail: reasonOf(err) })
      }
    )
    emit('handoff.code', { link: current.link })
  }

  async function handoffSend({ link, name, key, appKey }) {
    if (name === '') throw usage('the host name is empty')
    const normalized = keys.normalize(key)
    try {
      handoff.parseLink(link)
    } catch {
      throw usage('not a handoff link')
    }
    await handoff.send(link, { name, key: normalized, appKey })
  }

  async function vpnStart({ services, dnsUpstream }) {
    await vpnTurn(async () => {
      const plan = planVpn(services, dnsUpstream)
      // An undefined socketFactory takes VpnDns's default, the real UDP socket.
      const dns = new VpnDns({ names: plan.names, upstream: dnsUpstream, socketFactory: dnsSocketFactory })
      if (front !== null) {
        // The network stack stays on the front's port, and the connections through it go on.
        front.update({ addresses: plan.byAddress, dns })
      } else {
        const made = new VpnFront({
          addresses: plan.byAddress,
          open: async (host, service) => openStream(need(host), service),
          udp: (host, service) => flowFor(need(host), service),
          dns,
          log
        })
        await made.listen()
        front = made
      }
      emit('vpn', { port: front.port, addresses: plan.list })
    })
  }

  // testnet points the engine at a local test DHT (spec/ipc.md, testnet): only debug builds of the app send it, and only
  // before the engine has made its DHT, which a connect, relay or handoff request does.
  async function testnet({ bootstrap: nodes }) {
    if (dht !== null || making !== null) throw usage('the DHT is already made')
    if (nodes.length === 0 || nodes.length > 16) throw usage('testnet wants 1 to 16 bootstrap nodes')
    bootstrap = nodes.map((node) => {
      const m = /^([\d.]+):([1-9]\d{0,4})$/.exec(node)
      const port = m ? Number(m[2]) : 0
      if (!m || !isIPv4(m[1]) || port > 65535) throw usage('a bootstrap node is not IPv4 host:port')
      return { host: m[1], port }
    })
  }

  const handlers = {
    connect: request('connect', connect),
    close: request('close', close),
    status: request('status', status),
    relay: request('relay', relayRequest),
    'handoff.listen': request('handoff.listen', () => handoffTurn(handoffListen)),
    'handoff.cancel': request('handoff.cancel', () => handoffTurn(async () => stopHandoff())),
    'handoff.send': request('handoff.send', handoffSend),
    'vpn.start': request('vpn.start', vpnStart),
    'vpn.stop': request('vpn.stop', () => vpnTurn(stopFront)),
    testnet: request('testnet', testnet)
  }

  const server = ipc.createServer({ send, handlers })

  async function shutdown() {
    if (closed) return
    closed = true
    await vpnTurn(stopFront)
    await handoffTurn(async () => stopHandoff())
    const all = [...hosts.values()]
    hosts.clear()
    await Promise.all(all.map(closeHost))
    // A DHT still being made destroys itself when it lands (getDht), so waiting for it is enough.
    const pending = making
    making = null
    if (pending !== null) await pending.catch(noop)
    const old = dht
    dht = null
    if (old !== null) await destroyDht(old)
  }

  return {
    receive: (frame) => server.receive(frame),
    close: shutdown
  }
}

module.exports = { createEngine, checkDiscoveryPort }
