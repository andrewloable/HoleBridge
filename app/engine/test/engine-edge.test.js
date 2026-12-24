// Edge-case tests for the engine entry (lib/engine.js): request validation, the answers after close, a connect that is
// pending at close, malformed frames, and the reject event. They drive the engine with frames only (lib/ipc.js encodes the
// requests and decodes the replies), against the fake host (test/helpers/fake-host.js) on a hyperdht testnet. The helpers
// are copies of the ones in engine.test.js, which this file leaves as it is.
const test = require('brittle')
const b4a = require('b4a')
const DHT = require('hyperdht')
const createTestnet = require('hyperdht/testnet')
const TCP = require('bare-tcp')
const UDX = require('udx-native')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const ipc = require('../lib/ipc.js')
const keys = require('../lib/keys.js')
const handoff = require('../lib/handoff.js')
const { createEngine, checkDiscoveryPort } = require('../lib/engine.js')

// SETTLE bounds a wait for a message or a socket. REQUEST_SETTLE bounds a request, which derives keys (Argon2id) and may dial.
const SETTLE = 15000
const REQUEST_SETTLE = 30000

// The application key and the key of the first key-derivation vector, as engine.test.js uses them.
const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'
const ZERO_APP_KEY = b4a.alloc(32)

// A handoff link that parses (lib/handoff.js parseLink). No case below sends it: each one fails before the send.
const LINK = handoff.encodeLink('https://holebridge.loable.tech', {
  publicKey: 'ab'.repeat(32),
  secret: 'cd'.repeat(16),
  port: 4242,
  addresses: ['10.0.0.5']
})

// The reject reasons the engine sends: one fixed text per wire code (spec/ipc.md, rules for strings). The host's own
// text is never sent, and these are the texts the Go host uses for the same codes (internal/host/host.go).
const REFUSED_REASON = 'target refused the connection'
const TIMED_OUT_REASON = 'target did not answer in time'

const udx = new UDX()

function noop() {}

function delay(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

// within rejects if promise has not settled within ms, so a step that never finishes fails its test.
function within(promise, what, ms = SETTLE) {
  let timer
  const timeout = new Promise((resolve, reject) => {
    timer = setTimeout(() => reject(new Error(`${what} did not finish within ${ms} ms`)), ms)
  })
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer))
}

// poll checks every 50 ms until check returns a truthy value, and resolves with it. It rejects after ms.
async function poll(check, what, ms = SETTLE) {
  const deadline = Date.now() + ms
  while (true) {
    const value = check()
    if (value) return value
    if (Date.now() > deadline) throw new Error(`${what} did not happen within ${ms} ms`)
    await delay(50)
  }
}

// catchThrows runs a test body so that a throw fails only that test, and brittle does not end the whole run.
function catchThrows(fn) {
  return async (t) => {
    try {
      await fn(t)
    } catch (err) {
      t.fail(err.message)
    }
  }
}

// quiet runs a cleanup step and ignores its failure, so a cleanup never replaces the error of the test.
async function quiet(step) {
  try {
    await step()
  } catch {
    // already closed, or never started
  }
}

// hostServices are the services of the test host, as engine.test.js sets them up.
function hostServices(echo, udpEcho) {
  return [
    { name: 'web', kind: 'tcp', target: { port: echo.port } },
    { name: 'game', kind: 'udp', target: { port: udpEcho.port } },
    { name: 'refused', kind: 'tcp', target: 'refuse' },
    { name: 'hung', kind: 'tcp', target: 'hang' }
  ]
}

// connectBody is the connect request for the test host. The app knows no LAN address for it, so the route is direct.
function connectBody(ports = []) {
  return { host: 'home', key: TEST_KEY, appKey, lan: { addresses: [], port: 0, discoveryPort: 0 }, ports, bind: '127.0.0.1', identity: '', pin: '' }
}

// portOf is the local port the connect reply bound for a service.
function portOf(reply, service) {
  const entry = reply.ports.find((p) => p.service === service)
  return entry ? entry.port : 0
}

// createUdpEcho starts a UDP server on 127.0.0.1 that sends back every datagram it gets.
function createUdpEcho() {
  const socket = udx.createSocket()
  socket.on('error', noop)
  socket.on('message', (msg, from) => socket.trySend(msg, from.port, from.host))
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    close: () => socket.close()
  }
}

// connectTcp opens a TCP connection to 127.0.0.1:port.
function connectTcp(port) {
  return new Promise((resolve, reject) => {
    const socket = TCP.createConnection(port, '127.0.0.1')
    socket.once('connect', () => {
      socket.on('error', noop)
      resolve(socket)
    })
    socket.once('error', reject)
  })
}

// byteReader reads exact byte counts from a TCP socket. Bytes that arrive before a read wait for it.
function byteReader(socket) {
  let buf = b4a.alloc(0)
  let want = null
  const settle = () => {
    if (want === null || buf.length < want.n) return
    const bytes = b4a.from(buf.subarray(0, want.n))
    buf = buf.subarray(want.n)
    const { resolve } = want
    want = null
    resolve(bytes)
  }
  socket.on('data', (chunk) => {
    buf = b4a.concat([buf, chunk])
    settle()
  })
  socket.on('error', noop)
  return {
    read: (n, what = 'bytes') => within(new Promise((resolve) => {
      want = { n, resolve }
      settle()
    }), what)
  }
}

// echoTcp sends text to a local port and resolves with the bytes that come back.
async function echoTcp(port, text) {
  const socket = await within(connectTcp(port), 'the local connection')
  try {
    const reader = byteReader(socket)
    socket.write(b4a.from(text))
    return b4a.toString(await reader.read(b4a.byteLength(text), 'the echo'))
  } finally {
    socket.destroy()
  }
}

// stopsListening resolves true once a connection to 127.0.0.1:port is refused, which it is when nothing listens there.
async function stopsListening(port) {
  const deadline = Date.now() + SETTLE
  while (Date.now() < deadline) {
    const refused = await new Promise((resolve) => {
      const socket = TCP.createConnection(port, '127.0.0.1')
      socket.once('connect', () => {
        socket.destroy()
        resolve(false)
      })
      socket.once('error', () => resolve(true))
    })
    if (refused) return true
    await delay(50)
  }
  return false
}

// startRig creates an engine whose frames are decoded into out, and kept as sent in raw. request sends a request with the
// next id and resolves with the body of its reply. event resolves with the body of the first event of that name that match
// accepts, whether it came before or after the call.
function startRig(testnet) {
  const raw = []
  const out = []
  const engine = createEngine({
    send: (frame) => {
      raw.push(frame)
      out.push(ipc.decode(frame))
    },
    testnetBootstrap: testnet.bootstrap
  })
  let nextId = 1
  return {
    engine,
    raw,
    out,
    async request(name, body) {
      const id = nextId++
      await within(engine.receive(ipc.encode({ name, id, body })), `the ${name} request`, REQUEST_SETTLE)
      const reply = await poll(
        () => out.find((m) => m.name === 'reply' && m.id === id),
        `the reply to ${name}`
      )
      return reply.body
    },
    async event(name, match = () => true) {
      const message = await poll(
        () => out.find((m) => m.id === 0 && m.name === name && match(m.body)),
        `the ${name} event`
      )
      return message.body
    },
    close: () => engine.close()
  }
}

// withTestnet runs fn with a testnet and destroys it afterwards, also when fn throws.
async function withTestnet(fn) {
  const testnet = await createTestnet(5)
  try {
    await fn({ testnet })
  } finally {
    await quiet(() => testnet.destroy())
  }
}

// withHost runs fn with a testnet and a fake host that serves hostServices. Every resource is closed afterwards.
async function withHost(fn) {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const udpEcho = createUdpEcho()
    let host = null
    try {
      host = await createFakeHost({
        testnet,
        key: TEST_KEY,
        appKey,
        services: hostServices(echo, udpEcho)
      })
      await fn({ testnet, host })
    } finally {
      if (host !== null) await quiet(() => host.close())
      await quiet(() => udpEcho.close())
      await quiet(() => echo.close())
    }
  })
}

// withEngine runs fn with a host and an engine (startRig) on the testnet, and closes the engine afterwards.
async function withEngine(fn) {
  await withHost(async (ctx) => {
    const rig = startRig(ctx.testnet)
    try {
      await fn({ ...ctx, rig })
    } finally {
      await quiet(() => rig.close())
    }
  })
}

// startBlackHole runs a DHT server under the host key pair of TEST_KEY. It admits every dialer and never answers the
// holebridge handshake, so a connect that dials it waits for that handshake. seen collects each connection accepted.
async function startBlackHole(testnet) {
  const pairs = await keys.derive(keys.normalize(TEST_KEY), appKey)
  const dht = new DHT({ bootstrap: testnet.bootstrap })
  const seen = []
  const server = dht.createServer({ firewall: () => false })
  server.on('connection', (conn) => {
    conn.on('error', noop)
    seen.push(conn)
  })
  try {
    await dht.fullyBootstrapped()
    await server.listen(pairs.host)
  } catch (err) {
    await quiet(() => dht.destroy())
    throw err
  }
  return {
    seen,
    close: async () => {
      await quiet(() => server.close())
      await quiet(() => dht.destroy())
    }
  }
}

test('connect refuses a bad host, key, bind, saved port or LAN block with its code, and registers no host', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      const bad = [
        { label: 'an empty host name', body: { ...connectBody(), host: '' }, code: 'HB-USAGE' },
        { label: 'a key of three symbols', body: { ...connectBody(), key: 'ABC' }, code: 'HB-KEY-INVALID' },
        { label: 'a key with U, which is no symbol', body: { ...connectBody(), key: '7KQ-M4X-9TU' }, code: 'HB-KEY-INVALID' },
        { label: 'an empty bind address', body: { ...connectBody(), bind: '' }, code: 'HB-USAGE' },
        { label: 'bind localhost', body: { ...connectBody(), bind: 'localhost' }, code: 'HB-USAGE' },
        { label: 'bind ::', body: { ...connectBody(), bind: '::' }, code: 'HB-USAGE' },
        { label: 'bind 192.168.1.5', body: { ...connectBody(), bind: '192.168.1.5' }, code: 'HB-USAGE' },
        { label: 'a saved port of 65536', body: connectBody([{ service: 'web', port: 65536 }]), code: 'HB-USAGE' },
        { label: 'a LAN port of 70000', body: { ...connectBody(), lan: { addresses: [], port: 70000, discoveryPort: 0 } }, code: 'HB-USAGE' },
        { label: 'a LAN address that is IPv6', body: { ...connectBody(), lan: { addresses: ['::1'], port: 5, discoveryPort: 0 } }, code: 'HB-USAGE' },
        { label: 'a LAN address out of range', body: { ...connectBody(), lan: { addresses: ['999.1.1.1'], port: 5, discoveryPort: 0 } }, code: 'HB-USAGE' }
      ]
      for (const { label, body, code } of bad) {
        const reply = await rig.request('connect', body)
        t.is(reply.ok, false, `${label}: connect is refused`)
        t.is(reply.code, code, `${label}: with ${code}`)
        const status = await rig.request('status', { host: body.host })
        t.is(status.code, 'HB-USAGE', `${label}: the host is not registered, so status is HB-USAGE`)
      }
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('a second connect for a connected host attaches to it, and one with another key, application key or bind is HB-USAGE', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const first = await rig.request('connect', connectBody())
    t.ok(first.ok, 'the first connect is ok')
    const open = await connectTcp(portOf(first, 'web'))
    const again = await rig.request('connect', connectBody())
    t.ok(again.ok, 'the same connect is ok: the app was opened again')
    t.alike(again.ports, first.ports, 'with the ports of the first')
    t.alike(again.services, first.services, 'and its services')
    t.is(again.route, first.route, 'and its route')
    open.write(b4a.from('go on'))
    t.is(b4a.toString(await new Promise((resolve) => open.once('data', resolve))), 'go on', 'a connection from before goes on')
    open.destroy()
    for (const other of [{ key: 'HJKMNPQRS' }, { appKey: b4a.alloc(32, 9) }, { bind: '0.0.0.0' }]) {
      const refused = await rig.request('connect', { ...connectBody(), ...other })
      t.is(refused.code, 'HB-USAGE', `another ${Object.keys(other)[0]} is refused with HB-USAGE`)
    }
    const status = await rig.request('status', { host: 'home' })
    t.ok(status.ok, 'the first host still answers status')
    t.is(await echoTcp(portOf(first, 'web'), 'still here'), 'still here', 'and its service still answers on its port')
  })
}))

test('relay refuses a bad key with HB-KEY-INVALID, and an empty key with 32 zero bytes replies ok', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      const bad = await rig.request('relay', { key: 'bad', appKey })
      t.is(bad.ok, false, 'relay with the key "bad" is refused')
      t.is(bad.code, 'HB-KEY-INVALID', 'with HB-KEY-INVALID')
      const none = await rig.request('relay', { key: '', appKey: ZERO_APP_KEY })
      t.ok(none.ok, 'relay with an empty key (no relay) replies ok')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('handoff.send refuses a bad link, name or key with its code, and handoff.cancel with nothing listening replies ok', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      const bad = [
        { label: 'an empty link', body: { link: '', name: 'home', key: TEST_KEY, appKey }, code: 'HB-USAGE' },
        { label: 'a link that is not a handoff link', body: { link: 'not a link', name: 'home', key: TEST_KEY, appKey }, code: 'HB-USAGE' },
        { label: 'an empty name', body: { link: LINK, name: '', key: TEST_KEY, appKey }, code: 'HB-USAGE' },
        { label: 'a key of two symbols', body: { link: LINK, name: 'home', key: 'zz', appKey }, code: 'HB-KEY-INVALID' }
      ]
      for (const { label, body, code } of bad) {
        const reply = await rig.request('handoff.send', body)
        t.is(reply.ok, false, `${label}: handoff.send is refused`)
        t.is(reply.code, code, `${label}: with ${code}`)
      }
      const cancel = await rig.request('handoff.cancel', {})
      t.ok(cancel.ok, 'handoff.cancel with nothing listening replies ok')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('vpn.start refuses a bad address, service, port, DNS server or host with its code, and emits no vpn event', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const web = { host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }
    const game = { host: 'home', service: 'game', address: '198.18.0.3', port: portOf(reply, 'game') }
    const cases = [
      { label: 'the DNS address 198.18.0.1 as a service address', services: [{ ...web, address: '198.18.0.1' }], code: 'HB-USAGE' },
      { label: 'an address outside 198.18.0.0/16', services: [{ ...web, address: '10.0.0.1' }], code: 'HB-USAGE' },
      { label: 'an octet above 255', services: [{ ...web, address: '198.18.256.1' }], code: 'HB-USAGE' },
      { label: 'one address for two services', services: [web, { ...game, address: web.address }], code: 'HB-USAGE' },
      { label: 'one service twice', services: [web, { ...web, address: '198.18.0.4' }], code: 'HB-USAGE' },
      { label: 'a service the host does not share', services: [{ ...web, service: 'nope' }], code: 'HB-UNKNOWN-SERVICE' },
      { label: 'a service port of 70000', services: [{ ...web, port: 70000 }], code: 'HB-USAGE' },
      { label: 'a DNS server given as a host name', services: [web], dnsUpstream: ['localhost'], code: 'HB-USAGE' },
      { label: 'a DNS server given as IPv6', services: [web], dnsUpstream: ['::1'], code: 'HB-USAGE' },
      { label: 'a DNS server with port 0', services: [web], dnsUpstream: ['1.1.1.1:0'], code: 'HB-USAGE' },
      { label: 'an empty DNS server', services: [web], dnsUpstream: [''], code: 'HB-USAGE' },
      { label: 'a host that is not connected', services: [{ ...web, host: 'nobody' }], code: 'HB-USAGE' }
    ]
    for (const { label, services, dnsUpstream = [], code } of cases) {
      const answer = await rig.request('vpn.start', { services, dnsUpstream })
      t.is(answer.ok, false, `${label}: vpn.start is refused`)
      t.is(answer.code, code, `${label}: with ${code}`)
    }
    t.is(rig.out.filter((m) => m.name === 'vpn').length, 0, 'no refused vpn.start emitted a vpn event')
    const stop = await rig.request('vpn.stop', {})
    t.ok(stop.ok, 'vpn.stop with no front replies ok')
  })
}))

test('a second vpn.start keeps the front and its connections, and gives the service its new address', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const first = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
      dnsUpstream: []
    })
    t.ok(first.ok, 'the first vpn.start replies ok')
    const vpn1 = await rig.event('vpn')
    const open = await connectTcp(vpn1.port)
    const read = () =>
      new Promise((resolve, reject) => {
        open.once('data', (d) => resolve(b4a.toString(d, 'hex')))
        open.once('close', () => reject(new Error('the connection closed')))
      })
    open.write(b4a.from([5, 1, 0]))
    await read()
    open.write(b4a.from([5, 1, 0, 1, 198, 18, 0, 2, 0, 80]))
    t.is((await read()).slice(0, 4), '0500', 'a connection to the service is open')

    const second = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'web', address: '198.18.0.9', port: portOf(reply, 'web') }],
      dnsUpstream: []
    })
    t.ok(second.ok, 'the second vpn.start replies ok')
    const vpn2 = await rig.event('vpn', (b) => b.addresses[0].address === '198.18.0.9')
    t.is(vpn2.port, vpn1.port, 'the port stays, so the network stack still reaches the front')
    t.alike(
      vpn2.addresses,
      [{ host: 'home', service: 'web', address: '198.18.0.9', name: 'web.home.internal' }],
      'and the new address of the service'
    )
    const echoed = read()
    open.write(b4a.from('go on'))
    t.is(await echoed, b4a.toString(b4a.from('go on'), 'hex'), 'the open connection goes on')
    open.destroy()
    const probe = await connectTcp(vpn2.port)
    probe.write(b4a.from([5, 1, 0]))
    await new Promise((resolve) => probe.once('data', resolve))
    probe.write(b4a.from([5, 1, 0, 1, 198, 18, 0, 9, 0, 80]))
    const rep = await new Promise((resolve) => probe.once('data', resolve))
    t.is(rep[1], 0, 'and the new address reaches the service')
    probe.destroy()
  })
}))

test('after close every request replies HB-ENGINE-DOWN, a second close resolves, and the listeners stop', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')

    await within(rig.close(), 'the engine close', 5000)
    t.pass('close resolves')
    const requests = [
      ['connect', connectBody()],
      ['close', { host: 'home' }],
      ['status', { host: 'home' }],
      ['relay', { key: '', appKey: ZERO_APP_KEY }],
      ['handoff.listen', {}],
      ['handoff.cancel', {}],
      ['handoff.send', { link: LINK, name: 'home', key: TEST_KEY, appKey }],
      ['vpn.start', { services: [], dnsUpstream: [] }],
      ['vpn.stop', {}]
    ]
    for (const [name, body] of requests) {
      const answer = await rig.request(name, body)
      t.is(answer.ok, false, `${name} after close is refused`)
      t.is(answer.code, 'HB-ENGINE-DOWN', `${name} after close replies HB-ENGINE-DOWN`)
    }
    await within(rig.close(), 'a second engine close', 5000)
    t.pass('a second close resolves without error')
    t.ok(await stopsListening(portOf(reply, 'web')), 'the local listener of the service is closed')
    t.ok(await stopsListening(vpn.port), 'the VPN front no longer listens')
  })
}))

test('a connect pending at close is answered once the engine closes', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const blackHole = await startBlackHole(testnet)
    const rig = startRig(testnet)
    try {
      // The connect waits for the handshake of the black hole, so it is still pending when the engine closes.
      const pending = rig.request('connect', connectBody())
      pending.catch(noop)
      const dialed = await poll(() => blackHole.seen.length > 0, 'the connect dialing the black hole')
      t.ok(dialed, 'the engine dials the host, and the host accepts the connection')
      await delay(500)
      t.is(rig.out.filter((m) => m.name === 'reply').length, 0, 'no reply has come while the connect is pending')

      await within(rig.close(), 'the engine close', 5000)
      t.pass('close resolves within 5 s while the connect is pending')
      const reply = await within(pending, 'the pending connect reply', 5000)
      t.is(reply.ok, false, 'the pending connect is answered with ok false')
      t.ok(typeof reply.code === 'string' && reply.code.startsWith('HB-'), 'with an HB code')
    } finally {
      await quiet(() => rig.close())
      await quiet(() => blackHole.close())
    }
  })
}))

test('a malformed frame never throws out of receive: it gets one HB-IPC-DESYNC error event with id 0 and no reply', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      const connectFrame = ipc.encode({ name: 'connect', id: 5, body: connectBody() })
      const frames = [
        { label: 'an empty frame', frame: b4a.alloc(0) },
        { label: 'a frame of one byte', frame: b4a.from([1]) },
        {
          label: 'a close request with one byte more',
          frame: b4a.concat([ipc.encode({ name: 'close', id: 2, body: { host: 'home' } }), b4a.from([0])])
        },
        {
          label: 'a reply (type 0) sent as a request',
          frame: ipc.encode({ name: 'reply', id: 3, body: { ok: true, code: '', detail: '', route: '', services: [], ports: [] } })
        },
        {
          label: 'an event (type 100) sent as a request',
          frame: ipc.encode({ name: 'route', id: 0, body: { host: 'home', route: 'direct' } })
        },
        { label: 'a status request with id 0', frame: b4a.from([3, 0, 1, 120]) },
        { label: 'a frame of type 50, which no message has', frame: b4a.from([50, 1]) }
      ]
      for (let n = 0; n < connectFrame.length; n++) {
        frames.push({ label: `the connect request cut to ${n} of ${connectFrame.length} bytes`, frame: connectFrame.subarray(0, n) })
      }

      const problems = []
      for (const { label, frame } of frames) {
        const before = rig.raw.length
        try {
          await within(rig.engine.receive(frame), label, REQUEST_SETTLE)
        } catch (err) {
          problems.push(`${label}: receive threw (${err.message})`)
          continue
        }
        const sent = rig.raw.slice(before)
        if (sent.length !== 1) {
          problems.push(`${label}: ${sent.length} frames were sent, not one`)
          continue
        }
        // Type 106 is the error event and id 0 the event id (spec/ipc.md, Events and Type numbers).
        const message = ipc.decode(sent[0])
        if (sent[0][0] !== 106 || sent[0][1] !== 0) problems.push(`${label}: the frame is not type 106 with id 0`)
        if (message.name !== 'error' || message.body.code !== 'HB-IPC-DESYNC') {
          problems.push(`${label}: the frame is not an HB-IPC-DESYNC error event`)
        }
      }
      t.alike(problems, [], `each of the ${frames.length} malformed frames gets one HB-IPC-DESYNC error event and no reply`)

      const still = await rig.request('close', { host: 'home' })
      t.ok(still.ok, 'the engine still answers a valid request afterwards')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('a host refusal emits a reject event with its code and the fixed reason, never the host text', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')

    // A local connection to a service makes the engine open a stream on it. The host rejects the refused service with
    // code 3 and the hung one with code 4. The fake host sends the reasons 'target refused' and 'target timed out'.
    const refusedSocket = await connectTcp(portOf(reply, 'refused'))
    const refusal = await rig.event('reject', (b) => b.service === 'refused')
    t.is(refusal.host, 'home', 'the reject event names the host')
    t.is(refusal.code, 'HB-TARGET-REFUSED', 'the refusal carries code 3 as HB-TARGET-REFUSED')
    t.is(refusal.reason, REFUSED_REASON, 'the reason is the fixed text for the code, not the host text')

    const hungSocket = await connectTcp(portOf(reply, 'hung'))
    const timeout = await rig.event('reject', (b) => b.service === 'hung')
    t.is(timeout.host, 'home', 'the timeout names the host')
    t.is(timeout.code, 'HB-TARGET-TIMEOUT', 'the timeout carries code 4 as HB-TARGET-TIMEOUT')
    t.is(timeout.reason, TIMED_OUT_REASON, 'the reason is the fixed text for the code, not the host text')

    refusedSocket.destroy()
    hungSocket.destroy()
  })
}))

// The tests of HoleBridge-hb5.23.13: connect's lan.discoveryPort. 0 means unknown; any other value must be a UDP port.

// lanDiscoveryBody is connectBody with a lan block whose discovery port is discoveryPort and whose LAN port is 0 (no LAN).
function lanDiscoveryBody(discoveryPort) {
  return { ...connectBody(), lan: { addresses: [], port: 0, discoveryPort } }
}

test('connect refuses a discovery port of 70000 with HB-USAGE, and accepts 0 and 65535', catchThrows(async (t) => {
  await withHost(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      const refused = await rig.request('connect', lanDiscoveryBody(70000))
      t.is(refused.ok, false, 'a discovery port of 70000: connect is refused')
      t.is(refused.code, 'HB-USAGE', 'with HB-USAGE')
      const status = await rig.request('status', { host: 'home' })
      t.is(status.code, 'HB-USAGE', 'the host is not registered, so status is HB-USAGE')
      for (const port of [0, 65535]) {
        const reply = await rig.request('connect', lanDiscoveryBody(port))
        t.ok(reply.ok, `a discovery port of ${port}: connect is ok`)
        const closed = await rig.request('close', { host: 'home' })
        t.ok(closed.ok, `a discovery port of ${port}: close replies ok`)
      }
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('checkDiscoveryPort refuses -1, 1.5, 70000 and NaN with HB-USAGE, and accepts 0, 1 and 65535', catchThrows((t) => {
  // The IPC cannot carry -1 or 1.5 (compact-encoding throws on -1 and writes 1.5 as 1), so this check is tested on its own.
  const refusedWith = (value) => {
    try {
      checkDiscoveryPort(value)
    } catch (err) {
      return err.code
    }
    return null
  }
  for (const value of [-1, 1.5, 70000, NaN]) {
    t.is(refusedWith(value), 'HB-USAGE', `${value} is refused with HB-USAGE`)
  }
  for (const value of [0, 1, 65535]) {
    t.is(refusedWith(value), null, `${value} is accepted`)
  }
}))

// startPublicRig is startRig for an engine made without a testnet bootstrap, as the app makes it: only a testnet
// request points it at a test DHT.
function startPublicRig() {
  const out = []
  const engine = createEngine({ send: (frame) => out.push(ipc.decode(frame)) })
  let nextId = 1
  return {
    async request(name, body) {
      const id = nextId++
      await within(engine.receive(ipc.encode({ name, id, body })), `the ${name} request`, REQUEST_SETTLE)
      return (await poll(() => out.find((m) => m.name === 'reply' && m.id === id), `the reply to ${name}`)).body
    },
    close: () => engine.close()
  }
}

test('a testnet request before any connect points the engine at that DHT, and the host is reached on it', catchThrows(async (t) => {
  await withHost(async ({ testnet }) => {
    const rig = startPublicRig()
    try {
      const nodes = testnet.bootstrap.map(({ host, port }) => `${host}:${port}`)
      const set = await rig.request('testnet', { bootstrap: nodes })
      t.ok(set.ok, 'testnet replies ok')
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reaches the host on the testnet')
      t.is(reply.route, 'direct', 'over the DHT')
      const again = await rig.request('testnet', { bootstrap: nodes })
      t.is(again.code, 'HB-USAGE', 'a testnet request after the DHT is made replies HB-USAGE')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('a testnet request with no node, too many nodes or a node that is not IPv4 host:port replies HB-USAGE', catchThrows(async (t) => {
  const rig = startPublicRig()
  try {
    const bad = [
      { label: 'no node', bootstrap: [] },
      { label: '17 nodes', bootstrap: Array.from({ length: 17 }, (_, i) => `192.0.2.1:${i + 1}`) },
      { label: 'a host name', bootstrap: ['localhost:49737'] },
      { label: 'no port', bootstrap: ['192.0.2.1'] },
      { label: 'port 0', bootstrap: ['192.0.2.1:0'] },
      { label: 'port 65536', bootstrap: ['192.0.2.1:65536'] },
      { label: 'an octet of 256', bootstrap: ['192.0.2.256:49737'] },
      { label: 'IPv6', bootstrap: ['[::1]:49737'] },
      { label: 'a good node then a bad one', bootstrap: ['192.0.2.1:49737', 'x'] }
    ]
    for (const { label, bootstrap } of bad) {
      const reply = await rig.request('testnet', { bootstrap })
      t.is(reply.code, 'HB-USAGE', `${label}: HB-USAGE`)
    }
    t.ok((await rig.request('testnet', { bootstrap: ['192.0.2.1:49737'] })).ok, 'a good list is still taken afterwards')
  } finally {
    await quiet(() => rig.close())
  }
}))
