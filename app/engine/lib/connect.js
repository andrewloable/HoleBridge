// Connect over the direct route: dial the host's key-derived public key with HyperDHT, open the
// 'holebridge' channel and exchange handshakes (docs/architecture.md, "Direct route (connection flow)").

const c = require('compact-encoding')
const keys = require('./keys.js')
const protocol = require('./protocol.js')
const { Session, Budget, Counter, Keep } = require('./mux.js')
const { checkIdentity } = require('./identity.js')
const { relayPolicy, shouldForceRelay } = require('./relay.js')
const { guardedProtomux } = require('./frame-guard.js')

const PROTOCOL = 'holebridge'
const VERSION = 1
// The handshake flags this engine supports. Unordered datagrams: the connection carries them, and the
// UDP task routes them. Stream resume (lib/mux.js): offered since the Go host interop test covers it
// (interop/resume_test.go). Discovery port: this engine reads the host's LAN discovery port, which
// the host sends only to an app that sets the flag (lib/protocol.js). Relayed: this engine reads the host's
// flag that a DHT session came through the relay, so its route is 'relay'; the host sets it only for an app
// that sets it (decisions D39). Identity: this engine checks the host's identity proof (lib/identity.js). PIN: it answers
// a host whose key wants one (docs/designs/pin.md).
const SUPPORTED_FLAGS =
  protocol.FLAG.resume |
  protocol.FLAG.datagrams |
  protocol.FLAG.pin |
  protocol.FLAG.identity |
  protocol.FLAG.discoveryPort |
  protocol.FLAG.relayed
// How long a search may take before it gives up (spec/ipc.md: 60 s).
const LOOKUP_TIMEOUT = 60 * 1000
const MIB = 1024 * 1024
// The receive budget (64 MiB in the app) and the stream count (1024) are shared by every session of
// the process (docs/architecture.md, Limits).
const budget = new Budget(64 * MIB)
const counter = new Counter(1024)
// The bytes kept for resending streams after a reattach: 32 MiB in all over the process (docs/architecture.md, Limits).
const keep = new Keep()
// muxes maps each HostSession to its mux session, so that adopt(prev) can hand prev's streams over.
const muxes = new WeakMap()

// hbError makes an error that carries an HB code and the reason, as keys.js does for its errors.
function hbError(code, reason) {
  return Object.assign(new Error(`${code}: ${reason}`), { name: 'HbError', code, reason })
}

// pinWrong is the error for a PIN the host refused. wait is the seconds until it looks at another one, 0 for at once.
function pinWrong(wait) {
  const reason = wait > 0 ? `the host looks at another PIN in ${wait} s` : 'the host refused the PIN'
  return Object.assign(hbError('HB-PIN-WRONG', reason), { wait })
}

// lookupError is the error a connect rejects with before the handshake: an HB error passes through, and
// anything else (HyperDHT's PEER_NOT_FOUND, a failed punch, a closed connection) means no answer from
// the host. The HyperDHT error stays as the cause, so connectDirect can read its code (shouldForceRelay).
function lookupError(err) {
  if (err && typeof err.code === 'string' && err.code.startsWith('HB-')) return err
  const why = err && err.code ? `no answer from the host (${err.code})` : 'no answer from the host'
  return Object.assign(hbError('HB-LOOKUP-TIMEOUT', why), { cause: err })
}

// handshake is the protocol's handshake encoding, but the version is read first. A host on another
// version is reported as a mismatch, and its handshake never fails to decode whatever else it carries.
const handshake = {
  preencode: protocol.handshake.preencode,
  encode: protocol.handshake.encode,
  decode(state) {
    const start = state.start
    const version = c.uint.decode(state)
    if (version !== VERSION) return { version, flags: 0, services: [] }
    state.start = start
    return protocol.handshake.decode(state)
  }
}

/**
 * connectDirect({ dht, key, appKey, relayKey, identity, pin, flags, lookupTimeout }) -> Promise<HostSession>
 *
 * dht is a HyperDHT the caller owns and this does not destroy. key is the typed key, appKey the 32-byte
 * application key. relayKey, when set, is the deployment's relay key: the dial may go through that relay
 * (relay.js), and the dht should come from createDht with the same key. identity is the host's pinned identity
 * (lib/identity.js) and pin the PIN of the key, a secret; both default to '', none. flags are the app's handshake
 * flag bits (lan is not allowed here), default the flags this engine supports. lookupTimeout is the ms
 * the search and the handshake may take before HB-LOOKUP-TIMEOUT, default 60000.
 *
 * Rejects with HB-LOOKUP-TIMEOUT when no host answers (HyperDHT's PEER_NOT_FOUND included) or the
 * handshake does not come in time, and with HB-VERSION-MISMATCH when the host speaks another version. Rejects with
 * HB-IDENTITY-CHANGED when the host does not prove the pinned identity, before anything else of the host is used. A
 * host that wants a PIN rejects with HB-PIN-REQUIRED without one, and with HB-PIN-WRONG, whose wait field is the
 * seconds until the host looks at another PIN, when it refuses this one.
 *
 * With a relay key, a first dial that fails with a hole-punch code (relay.js shouldForceRelay) is retried once
 * with the relay forced, unless the first dial already offered the relay. HyperDHT does not retry by itself. The
 * retry gets only the rest of lookupTimeout, so the whole search stays within it.
 *
 * The HostSession has services (the host's handshake list), lan (its lan block, or null), flags (its
 * handshake flags), identity (the identity it proved, or ''), route ('direct', or 'relay' when the host's handshake carries FLAG.relayed, see openSession),
 * open(service) -> Promise<Stream>, destroy(), adopt(prev), and the UDP calls
 * sendFlow, sendDatagram and sendUnordered (lib/udp.js). on(event, fn) takes 'close', 'datagram' (a host
 * datagram, { flow, payload }), 'drain' (the ordered channel can take more) and 'services' (the host's new service
 * list after a reload, see applyServices). HyperDHT does not say on the connection whether a relay carried it, so
 * the host says so in its handshake (decisions D39).
 */
async function connectDirect({
  dht,
  key,
  appKey,
  relayKey,
  identity = '',
  pin = '',
  flags = SUPPORTED_FLAGS,
  lookupTimeout = LOOKUP_TIMEOUT
}) {
  const pairs = await keys.derive(key, appKey)
  const opts = { keyPair: pairs.client }
  // With the relay key the dial may go through the relay (relay.js): the policy offers it when this side's NAT
  // randomizes, or when connectDirect forces it on the retry below. Without a relay key, dht.connect gets no relayThrough.
  let policy = null
  if (relayKey !== undefined && relayKey !== null) {
    const { server } = await keys.deriveRelay(relayKey, appKey)
    policy = relayPolicy({ relayServerPublicKey: server.publicKey, dht })
    opts.relayThrough = policy
  }
  const started = Date.now()
  const offered = policy !== null && policy(false) !== null // the first dial offers the relay by itself (randomized NAT)
  try {
    return await openSession(dht.connect(pairs.host.publicKey, opts), { route: 'direct', identity, pin, flags, lookupTimeout })
  } catch (err) {
    // HyperDHT never retries through the relay after a failed punch, so the engine does, once: only with a relay key,
    // only for a punch-failure code, and only when the first dial did not already offer the relay.
    if (policy === null || offered || !shouldForceRelay(err && err.cause)) throw err
    const left = Math.max(1, lookupTimeout - (Date.now() - started))
    return openSession(dht.connect(pairs.host.publicKey, { ...opts, relayThrough: policy(true) }), {
      route: 'direct',
      identity,
      pin,
      flags,
      lookupTimeout: left
    })
  }
}

/**
 * openSession(conn, { route, identity, pin, flags, lookupTimeout }) -> Promise<HostSession>
 *
 * The channel setup both routes share (docs/architecture.md, "Direct route" and "Session over the LAN").
 * conn is the Noise stream to the host, under the client key pair and expecting the host public key: the
 * DHT's stream for the direct route, the LAN stream for lib/lan-session.js. It opens the 'holebridge'
 * channel, exchanges the handshakes and resolves with the HostSession. Its route is route, except that a DHT
 * session (route 'direct') whose host handshake carries FLAG.relayed reports 'relay' (decisions D39); the LAN route
 * ignores the flag. identity and pin are connectDirect's. Rejects, and destroys conn, as connectDirect does. The receive budget and the stream count are
 * shared by every route.
 */
function openSession(conn, { route, identity = '', pin = '', flags = SUPPORTED_FLAGS, lookupTimeout = LOOKUP_TIMEOUT }) {
  // The guard refuses a control batch inside a control batch before protomux decodes it (lib/frame-guard.js).
  const mux = guardedProtomux(conn)
  const closeListeners = []
  // The events the UDP layer (lib/udp.js) uses: a datagram from the host, and the ordered channel's drain.
  const datagramListeners = []
  const drainListeners = []
  // The services listeners get the host's new service list, from a services message (message 8).
  const servicesListeners = []
  const eventListeners = {
    close: closeListeners,
    datagram: datagramListeners,
    drain: drainListeners,
    services: servicesListeners
  }
  const emit = (event, arg) => {
    for (const listener of eventListeners[event]) listener(arg)
  }
  let pending = null // { resolve, reject } until the host's handshake settles the connect
  let channel = null
  let session = null
  let hostSession = null // the HostSession, set when the handshake settles the connect
  let ready = null // ready(services) settles the connect: from the handshake, or once the host has taken the PIN
  let closed = false

  const connected = new Promise((resolve, reject) => {
    pending = { resolve, reject }
  })
  // A connection that is already destroyed closes before the caller has a handler on this promise; without this line that
  // rejection is unhandled and ends the process. The caller still gets the rejection through the returned promise.
  connected.catch(() => {})

  // close tears the connection down, once. Before the handshake it rejects connectDirect; after it, the
  // close listeners get the error, if any. The transport is gone, so the mux session detaches: a session with
  // resume keeps its streams for the grace period, and any other closes them.
  const close = (err) => {
    if (closed) return
    closed = true
    clearTimeout(timer)
    if (session) session.detach()
    if (channel) channel.close()
    conn.destroy()
    if (pending) pending.reject(lookupError(err))
    else for (const listener of closeListeners) listener(err)
  }

  const timer = setTimeout(
    () => close(hbError('HB-LOOKUP-TIMEOUT', `no answer from the host within ${lookupTimeout} ms`)),
    lookupTimeout
  )
  conn.on('error', close)
  conn.on('close', () => close())
  // An unordered datagram from the host, on the DHT route (the LAN route is TCP and has none). A frame that does not
  // decode is dropped, as UDP drops it.
  conn.on('message', (buffer) => {
    if (closed || route === 'lan') return
    let m = null
    try {
      m = c.decode(protocol.unordered, buffer)
    } catch {
      return
    }
    emit('datagram', m)
  })

  // A message that the session rejects closes the connection, as a protocol break does on the host.
  const messages = protocol.messages.map((encoding, index) => ({
    encoding,
    onmessage(m) {
      try {
        if (hostSession === null) {
          // The host has the PIN and says nothing else before it answers it.
          if (index === 8) ready(m.services)
          else if (index === 12) close(pinWrong(m.wait))
          else throw new Error('a message before the answer to the PIN')
        } else if (index === 8) {
          // A services message is not a session message: it replaces the host's service list (applyServices), and the
          // services listeners get the new list.
          applyServices(hostSession, m.services)
          emit('services', hostSession.services)
        } else {
          session.receive(index, m)
        }
      } catch (err) {
        close(err)
      }
    }
  }))

  channel = mux.createChannel({
    protocol: PROTOCOL,
    handshake,
    messages,
    ondrain: () => emit('drain'),
    onopen(remote) {
      if (remote.version !== VERSION) {
        close(hbError(
          'HB-VERSION-MISMATCH',
          `this host speaks protocol v${remote.version} and this app speaks v${VERSION}: update the app from the store, or re-run the install script on the host`
        ))
        return
      }
      // The identity comes before the service list, any stream and the PIN: another server must not get to those.
      let proved
      try {
        proved = checkIdentity(identity, remote.identity, conn.handshakeHash)
      } catch (err) {
        close(err)
        return
      }
      session = new Session({
        role: 'app',
        // A closed connection sends nothing: a detached session may still have a write in flight.
        send: (index, m) => {
          if (!closed) channel.messages[index].send(m)
        },
        budget,
        counter,
        keep,
        datagram: (m) => emit('datagram', m)
      })
      // Resume needs both sides: this side asked for it in its flags, and the host set it in its handshake.
      if (flags & remote.flags & protocol.FLAG.resume) session.enableResume()
      // The host says a relay carried this session with FLAG.relayed (decisions D39). Only a DHT session can be relayed:
      // the LAN route keeps its label. The transport checks below still use route, not this label.
      const sessionRoute = route === 'direct' && (remote.flags & protocol.FLAG.relayed) !== 0 ? 'relay' : route
      const made = {
        services: [],
        lan: remote.lan || null,
        flags: remote.flags,
        identity: proved,
        route: sessionRoute,
        open: (service) => session.open(service),
        // The UDP flows (lib/udp.js) send through these. Once the session has ended they send nothing, and a
        // datagram is lost, as on any UDP path.
        sendFlow({ flow, service, payload }) {
          if (closed) return
          channel.messages[9].send({ flow, service, payload })
        },
        // Returns false, and takes nothing, while the ordered channel is full: the caller waits for 'drain'.
        sendDatagram({ flow, payload }) {
          if (closed) return true
          if (!channel.drained) return false
          channel.messages[10].send({ flow, payload })
          return true
        },
        sendUnordered({ flow, payload }) {
          if (closed || route === 'lan') return
          conn.trySend(c.encode(protocol.unordered, { flow, payload }))
        },
        on(event, listener) {
          if (!Object.hasOwn(eventListeners, event)) {
            throw new Error(`HostSession emits close, datagram, drain and services only, not ${event}`)
          }
          eventListeners[event].push(listener)
        },
        // adopt(prev) takes over the streams that prev, an earlier session of this host, detached (lib/mux.js).
        // It throws when they cannot move, and the caller then destroys prev.
        adopt(prev) {
          session.adopt(muxes.get(prev))
        },
        // destroy ends the streams the session holds, even after its transport has gone, and then the transport.
        destroy() {
          if (session) session.destroy()
          close()
        }
      }
      ready = (services) => {
        const { resolve } = pending
        pending = null
        clearTimeout(timer)
        made.services = services
        hostSession = made
        muxes.set(hostSession, session)
        resolve(hostSession)
      }
      if ((remote.flags & protocol.FLAG.pin) === 0) ready(remote.services)
      else if (pin === '') close(hbError('HB-PIN-REQUIRED', 'the host wants a PIN'))
      else channel.messages[11].send({ pin })
    },
    onclose: () => close()
  })

  if (channel) channel.open({ version: VERSION, flags, services: [] })
  else close(hbError('HB-LOOKUP-TIMEOUT', 'no connection to open the channel on'))
  return connected
}

/**
 * applyServices(hostSession, services) -> void
 *
 * Replaces the service list of an open connection with a services message (protocol message 8, docs/architecture.md,
 * Messages). hostSession is a HostSession that openSession resolved. services is the message's list of { name, kind,
 * port, origins } entries, the same shape as the handshake's. After it returns, hostSession.services is services.
 * openSession then emits 'services' on the HostSession with that list, and the engine rebinds its listeners and UDP
 * ports from it. Open streams and UDP flows are not touched: a removed service keeps them, as the host does
 * (internal/host/reload.go).
 */
function applyServices(hostSession, services) {
  hostSession.services = services
}

module.exports = { connectDirect, openSession, applyServices }
