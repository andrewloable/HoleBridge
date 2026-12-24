// Tests for the engine entry (lib/engine.js, which index.js wires to the Bare IPC): the requests of spec/ipc.md
// handled by the modules, against the fake host (test/helpers/fake-host.js) on a hyperdht testnet. Every test drives
// the engine with frames only: lib/ipc.js encodes the requests and decodes what the engine sends. Until the IMPL task
// lands, createEngine throws 'not implemented', so every test fails for that reason. catchThrows keeps one failing
// body from ending the run.
const test = require('brittle')
const b4a = require('b4a')
const DHT = require('hyperdht')
const createTestnet = require('hyperdht/testnet')
const TCP = require('bare-tcp')
const UDX = require('udx-native')
const sodium = require('sodium-universal')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const ipc = require('../lib/ipc.js')
const keys = require('../lib/keys.js')
const { encodeProbe } = require('../lib/lan-probe.js')
const { createEngine } = require('../lib/engine.js')

// SETTLE bounds a wait for a message or a socket. REQUEST_SETTLE bounds a request, which derives keys (Argon2id) and
// may dial. RECONNECT_SETTLE bounds the wait for a dropped session to come back.
const SETTLE = 15000
const REQUEST_SETTLE = 30000
const RECONNECT_SETTLE = 20000

// The application key and the key of the first key-derivation vector. Its relay key is the first relay vector's:
// the relay key is typed as TEST_KEY here, and the member public key is the one the relay test checks.
const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'
const memberKey = hex(vectors.relayKeys[0].publicKeys.member)

// SOCKS5 values (RFC 1928): the commands and the reply codes the tests check.
const CMD_CONNECT = 0x01
const CMD_UDP_ASSOCIATE = 0x03
const REP_SUCCEEDED = 0x00
const REP_HOST_UNREACHABLE = 0x04
const REP_CONNECTION_REFUSED = 0x05

// LISTED is the service list the connect reply and the services event carry for hostServices: name and kind, with the
// kinds of spec/ipc.md (3 tcp, 4 udp).
const LISTED = [
  { name: 'web', kind: 3 },
  { name: 'game', kind: 4 },
  { name: 'refused', kind: 3 },
  { name: 'hung', kind: 3 }
]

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

// catchThrows runs a test body so that a throw fails only that test. brittle ends the whole run when a body throws,
// and the stub throws 'not implemented' until the IMPL task lands.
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

// hostServices are the services of the test host: a TCP service to an echo server, a UDP service to a UDP echo
// server, and two services the host refuses (reject code 3) or holds (reject code 4) when they are opened.
function hostServices(echo, udpEcho) {
  return [
    { name: 'web', kind: 'tcp', target: { port: echo.port } },
    { name: 'game', kind: 'udp', target: { port: udpEcho.port } },
    { name: 'refused', kind: 'tcp', target: 'refuse' },
    { name: 'hung', kind: 'tcp', target: 'hang' }
  ]
}

// connectBody is the connect request for the test host. The app knows no LAN address for it, so the search goes to
// the DHT and the route is direct (the testnet has no LAN).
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

// udpClient opens a local UDP socket on 127.0.0.1. next() resolves with the datagrams it receives, in order.
function udpClient() {
  const socket = udx.createSocket()
  const inbox = []
  let waiting = null
  socket.on('error', noop)
  socket.on('message', (msg, from) => {
    if (waiting !== null) {
      const resolve = waiting
      waiting = null
      resolve({ msg, from })
    } else {
      inbox.push({ msg, from })
    }
  })
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    send(payload, port) {
      socket.trySend(b4a.from(payload), port, '127.0.0.1')
    },
    next(ms = SETTLE) {
      if (inbox.length > 0) return Promise.resolve(inbox.shift())
      return within(new Promise((resolve) => (waiting = resolve)), 'a datagram', ms)
    },
    close: () => quiet(() => socket.close())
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

// socksClient connects to the VPN front and asks for the no-authentication method (RFC 1928, section 3).
// The reply's method bytes are in method.
async function socksClient(port) {
  const socket = await within(connectTcp(port), 'the VPN front connection')
  const reader = byteReader(socket)
  socket.write(b4a.from([5, 1, 0]))
  const method = await reader.read(2, 'the method reply')
  return { socket, method, read: reader.read }
}

function ipv4(address) {
  return address.split('.').map(Number)
}

// socksRequest sends a SOCKS5 request for an IPv4 destination and resolves with the reply's REP code and bound address.
async function socksRequest(client, command, address, port) {
  client.socket.write(b4a.from([5, command, 0, 1, ...ipv4(address), port >> 8, port & 0xff]))
  const reply = await client.read(10, 'the SOCKS reply')
  return {
    rep: reply[1],
    bound: { address: [...reply.subarray(4, 8)].join('.'), port: (reply[8] << 8) | reply[9] }
  }
}

// socksDatagram wraps payload in the SOCKS5 UDP header for an IPv4 destination (RFC 1928, section 7).
function socksDatagram(address, port, payload) {
  return b4a.concat([b4a.from([0, 0, 0, 1, ...ipv4(address), port >> 8, port & 0xff]), b4a.from(payload)])
}

// dnsQuery builds a query for the A record of name, with id 0x1234 and recursion desired (RFC 1035, section 4.1).
function dnsQuery(name) {
  const labels = name.split('.').flatMap((label) => [label.length, ...b4a.from(label)])
  return b4a.from([0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, ...labels, 0, 0, 1, 0, 1])
}

// dnsHeader reads the id, the rcode and the answer count of a DNS reply (RFC 1035, section 4.1.1).
function dnsHeader(reply) {
  return { id: (reply[0] << 8) | reply[1], rcode: reply[3] & 0x0f, answers: (reply[6] << 8) | reply[7] }
}

// watchDefaultKeyPairs records the default key pair of every HyperDHT made until stop() is called. HyperDHT sets
// defaultKeyPair in its constructor (hyperdht/index.js), so a setter on its prototype sees each one. The route on the
// testnet is direct, so a relayed dial would not show the member key; the default key pair does.
function watchDefaultKeyPairs() {
  const seen = []
  const slot = Symbol('defaultKeyPair')
  Object.defineProperty(DHT.prototype, 'defaultKeyPair', {
    configurable: true,
    get() {
      return this[slot]
    },
    set(pair) {
      this[slot] = pair
      seen.push(pair)
    }
  })
  return {
    seen,
    stop: () => {
      delete DHT.prototype.defaultKeyPair
    }
  }
}

// startRig creates an engine whose frames are decoded into out. request sends a request with the next id and resolves
// with the body of its reply. event resolves with the body of the first event of that name that match accepts, whether
// it came before or after the call. options are passed to createEngine (its socketFactory and clock seams, lib/engine.js).
function startRig(testnet, options = {}) {
  const raw = []
  const out = []
  const engine = createEngine({
    send: (frame) => {
      raw.push(frame)
      out.push(ipc.decode(frame))
    },
    testnetBootstrap: testnet.bootstrap,
    ...options
  })
  let nextId = 1
  return {
    engine,
    raw, // every frame the engine has sent, as bytes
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
    messages: out, // every decoded frame the engine has sent, in order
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

// withHost runs fn with a testnet and a fake host that serves hostServices. Every resource is closed afterwards, also
// when fn throws. onStream is passed to the fake host (test/helpers/fake-host.js).
async function withHost(fn, { onStream = null, lan = false, origins = {} } = {}) {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const udpEcho = createUdpEcho()
    let host = null
    try {
      host = await createFakeHost({
        testnet,
        key: TEST_KEY,
        appKey,
        services: hostServices(echo, udpEcho).map((s) => ({ ...s, origins: origins[s.name] })),
        onStream,
        lan // false, or the handshake's LAN block (test/helpers/fake-host.js)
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
async function withEngine(fn, options) {
  await withHost(async (ctx) => {
    const rig = startRig(ctx.testnet)
    try {
      await fn({ ...ctx, rig })
    } finally {
      await quiet(() => rig.close())
    }
  }, options)
}

test('connect replies ok with the route, the services and their bound ports, then emits route and services', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    t.is(reply.code, '', 'and carries no code')
    t.is(reply.route, 'direct', 'the route is direct, since the testnet has no LAN for the host')
    t.alike(reply.services.map(({ name, kind }) => ({ name, kind })), LISTED, 'the services the host shares, with their kinds')
    t.alike(reply.ports.map((p) => p.service).sort(), LISTED.map((s) => s.name).sort(), 'a bound port for each service')
    t.ok(reply.ports.every((p) => p.port > 0), 'each bound port is a real port')
    const route = await rig.event('route', (b) => b.host === 'home' && b.route === 'direct')
    t.is(route.route, 'direct', 'a route event announces the route')
    const services = await rig.event('services', (b) => b.host === 'home')
    t.alike(services.list.map(({ name, kind }) => ({ name, kind })), LISTED, 'the services event lists the services')
    t.alike(services.ports, reply.ports, 'and the ports bound for them')
  })
}))

// ORIGIN is the origin the test host lists for its https service. The host owner lists it in the handshake, and the engine
// must pass it to the app unchanged.
const ORIGIN = 'https://site.example'

// withOriginsHost runs fn with a testnet, a fake host that lists ORIGIN for its https service 'site' (port hint 8443, which
// nothing answers, since the tests open no stream to it) and refuses 'ssh', and an engine on the testnet.
async function withOriginsHost(fn) {
  await withTestnet(async ({ testnet }) => {
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [
        { name: 'site', kind: 'https', target: { port: 8443 }, origins: [ORIGIN] },
        { name: 'ssh', kind: 'tcp', target: 'refuse' }
      ]
    })
    const rig = startRig(testnet)
    try {
      await fn({ host, rig })
    } finally {
      await quiet(() => rig.close())
      await quiet(() => host.close())
    }
  })
}

test('the connect reply and the services event carry each service port hint and the origins the host listed', catchThrows(async (t) => {
  await withOriginsHost(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const expected = [
      { name: 'site', kind: 1, portHint: 8443, origins: [ORIGIN] },
      { name: 'ssh', kind: 3, portHint: 0, origins: [] }
    ]
    t.alike(reply.services, expected, 'the reply lists each service with its kind, port hint and origins')
    const services = await rig.event('services', (b) => b.host === 'home')
    t.alike(services.list, expected, 'the services event lists them the same way')
  })
}))

test('the origins a host lists are not logged', catchThrows(async (t) => {
  // The engine's log writes each line to console.error (lib/log.js). The lines are kept here, and the console is put back
  // whatever happens.
  const lines = []
  const consoleError = console.error
  console.error = (line) => {
    lines.push(String(line))
  }
  try {
    await withOriginsHost(async ({ rig }) => {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      await rig.event('services', (b) => b.host === 'home')
    })
  } finally {
    console.error = consoleError
  }
  t.ok(
    lines.every((line) => !line.includes('site.example')),
    'no log line names an origin the host listed'
  )
}))

test('a local TCP connection to a bound port reaches the service', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const echoed = await echoTcp(portOf(reply, 'web'), 'hello, service')
    t.is(echoed, 'hello, service', 'the bytes come back from the service through the session')
  })
}))

test('a connect after HB-VERSION-MISMATCH starts a fresh search, and finds the host once it is updated', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const services = [{ name: 'web', kind: 'tcp', target: { port: echo.port } }]
    const rig = startRig(testnet)
    let host = await createFakeHost({ testnet, key: TEST_KEY, appKey, services, version: 2 })
    try {
      const first = await rig.request('connect', connectBody())
      t.is(first.code, 'HB-VERSION-MISMATCH', 'the host on version 2 is refused')
      const still = await rig.request('connect', connectBody())
      t.is(still.code, 'HB-VERSION-MISMATCH', 'the next connect asks the host again')

      await host.close()
      host = await createFakeHost({ testnet, key: TEST_KEY, appKey, services })
      const [again, extra] = await Promise.all([rig.request('connect', connectBody()), rig.request('connect', connectBody())])
      t.is(again.ok, true, 'the updated host is found')
      t.alike(extra.ports, again.ports, 'a second connect during the new search gets the same answer')
      t.is(await echoTcp(portOf(again, 'web'), 'hello'), 'hello', 'its service answers')
    } finally {
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => echo.close())
    }
  })
}))

test('close ends the session and listeners, unregisters the host and emits session up false', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    await rig.event('session', (b) => b.host === 'home' && b.up === true)
    const closed = await rig.request('close', { host: 'home' })
    t.ok(closed.ok, 'close replies ok')
    const down = await rig.event('session', (b) => b.host === 'home' && b.up === false)
    t.is(down.up, false, 'the session goes down')
    t.ok(await stopsListening(portOf(reply, 'web')), 'the local listener of the service is closed')
    const status = await rig.request('status', { host: 'home' })
    t.is(status.ok, false, 'status for the closed host fails')
    t.is(status.code, 'HB-USAGE', 'with HB-USAGE, since the host is no longer connected')
    const again = await rig.request('close', { host: 'home' })
    t.ok(again.ok, 'close of a host that is not connected replies ok')
  })
}))

test('status replies ok, then emits the route and the session, stream and flow counts', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    // One stream open to web, and one flow to game, so the counts are not all zero.
    const stream = await connectTcp(portOf(reply, 'web'))
    const reader = byteReader(stream)
    stream.write(b4a.from('a'))
    t.is(b4a.toString(await reader.read(1, 'the first echo')), 'a', 'the stream is open')
    const udp = udpClient()
    udp.send('ping', portOf(reply, 'game'))
    t.is(b4a.toString((await udp.next()).msg), 'ping', 'the flow to game is open')

    const status = await rig.request('status', { host: 'home' })
    t.ok(status.ok, 'status replies ok')
    const counts = await rig.event('status', (b) => b.host === 'home')
    t.is(counts.route, 'direct', 'the route')
    t.is(counts.sessions, 1, 'one session')
    t.is(counts.streams, 1, 'one open stream')
    t.is(counts.flows, 1, 'one UDP flow')

    stream.destroy()
    await udp.close()
  })
}))

// statusOf asks for the status of home and resolves with the body of the status event that answers it.
async function statusOf(rig) {
  const reply = await rig.request('status', { host: 'home' })
  if (!reply.ok) throw new Error(`status replied ${reply.code}`)
  const events = rig.messages.filter((m) => m.id === 0 && m.name === 'status' && m.body.host === 'home')
  return events[events.length - 1].body
}

// afterStreamsEnd resolves with the status of home once its streams count is 0, so the streams that were closed have
// been counted into the byte totals. A stream ends only after the close reaches the host and comes back, so it polls.
async function afterStreamsEnd(rig) {
  const deadline = Date.now() + SETTLE
  for (;;) {
    const status = await statusOf(rig)
    if (status.streams === 0) return status
    if (Date.now() >= deadline) throw new Error('streams did not drop to 0')
    await delay(50)
  }
}

test('status counts the payload bytes both ways, over a stream and a UDP flow, and keeps them when the local side closes', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const text = 'hello, service' // 14 bytes, sent to the echo and back
    const stream = await connectTcp(portOf(reply, 'web'))
    const reader = byteReader(stream)
    try {
      stream.write(b4a.from(text))
      t.is(b4a.toString(await reader.read(b4a.byteLength(text), 'the stream echo')), text, 'the stream echoes the bytes')
      const udp = udpClient()
      try {
        udp.send('ping', portOf(reply, 'game')) // 4 bytes, sent and echoed back
        t.is(b4a.toString((await udp.next()).msg), 'ping', 'the flow echoes the datagram')

        const open = await statusOf(rig)
        t.is(open.bytesOut, 14 + 4, 'status counts the bytes sent to the host: the stream and the flow')
        t.is(open.bytesIn, 14 + 4, 'and the bytes received from the host: the same')

        // The local side closes. The echo ends its side too, so the stream ends and leaves the open count, and its bytes
        // must not go with it.
        stream.destroy()
        const closed = await afterStreamsEnd(rig)
        t.alike([closed.bytesIn, closed.bytesOut], [14 + 4, 14 + 4], 'the bytes stay counted after the local side closes')
      } finally {
        await udp.close()
      }
    } finally {
      stream.destroy()
    }
  })
}))

test('status counts every byte of a stream that spans several data messages', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    // 150 KiB is more than two data messages (64 KiB each) in each direction.
    const size = 150 * 1024
    const payload = b4a.alloc(size)
    for (let i = 0; i < size; i++) payload[i] = i % 251
    const stream = await connectTcp(portOf(reply, 'web'))
    try {
      const reader = byteReader(stream)
      stream.write(payload)
      t.ok(b4a.equals(await reader.read(size, 'the large echo'), payload), 'the large payload comes back intact')
    } finally {
      stream.destroy()
    }
    const counts = await afterStreamsEnd(rig)
    t.alike([counts.bytesIn, counts.bytesOut], [size, size], 'status counts every byte each way')
  })
}))

test('the byte totals start again with the session: after a drop, only the bytes sent since the reconnect count', catchThrows(async (t) => {
  // The host's side of each connection is kept, so the test can drop the connection without stopping the host.
  const connections = []
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const stream = await connectTcp(portOf(reply, 'web'))
    const udp = udpClient()
    try {
      const reader = byteReader(stream)
      stream.write(b4a.from('first')) // 5 bytes, and the stream stays open through the drop
      t.is(b4a.toString(await reader.read(5, 'the first echo')), 'first', 'the stream echoes before the drop')
      udp.send('ping', portOf(reply, 'game')) // 4 bytes
      t.is(b4a.toString((await udp.next()).msg), 'ping', 'the flow echoes before the drop')
      const before = await statusOf(rig)
      t.alike([before.bytesIn, before.bytesOut], [5 + 4, 5 + 4], 'the totals count the stream and the flow')

      // The host drops the connection. The engine's session goes down, the open stream ends with it, and the route manager
      // reconnects by itself.
      connections[connections.length - 1].destroy()
      await rig.event('session', (b) => b.host === 'home' && b.up === false)
      // Nothing has moved since the drop, so the totals are 0 whether or not the new session is up yet.
      const down = await statusOf(rig)
      t.alike([down.bytesIn, down.bytesOut], [0, 0], 'the totals are 0 after the drop')

      udp.send('after', portOf(reply, 'game')) // 5 bytes, held until the new session is up
      t.is(b4a.toString((await udp.next(RECONNECT_SETTLE)).msg), 'after', 'the datagram reaches the service once the session is back')
      const again = await statusOf(rig)
      t.alike([again.bytesIn, again.bytesOut], [5, 5], 'the new session counts from zero: only the bytes sent since the reconnect')
    } finally {
      stream.destroy()
      await udp.close()
    }
  }, { onStream: (socket) => connections.push(socket) })
}))

test('relay with a key, then connect, uses the member key pair', catchThrows(async (t) => {
  await withHost(async ({ testnet }) => {
    const rig = startRig(testnet)
    const defaults = watchDefaultKeyPairs()
    try {
      const relay = await rig.request('relay', { key: TEST_KEY, appKey })
      t.ok(relay.ok, 'relay replies ok')
      t.ok(
        defaults.seen.some((pair) => b4a.equals(pair.publicKey, memberKey)),
        'the engine DHT takes the member public key of the relay vector as its default key pair'
      )
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'connect replies ok once the relay key is set')
      t.is(await echoTcp(portOf(reply, 'web'), 'relayed'), 'relayed', 'and the service is reached')
    } finally {
      defaults.stop()
      await quiet(() => rig.close())
    }
  })
}))

// The handoff listener takes its addresses from the machine's non-internal IPv4 interfaces (the DESIGN), so a machine
// with none (offline, a container with no network) cannot run this test.
const hasLanAddress = udx.networkInterfaces().some((i) => i.family === 4 && !i.internal)
if (!hasLanAddress) console.error('engine.test.js: the handoff test is skipped, this machine has no non-internal IPv4 address')

test('handoff.listen emits a handoff code, and a handoff.send from a second engine delivers handoff.received', { skip: !hasLanAddress }, catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const tv = startRig(testnet)
    const phone = startRig(testnet)
    try {
      const listen = await tv.request('handoff.listen', {})
      t.ok(listen.ok, 'handoff.listen replies ok')
      const code = await tv.event('handoff.code')
      t.ok(/^https:\/\//.test(code.link), 'the code is an https link')
      const sent = await phone.request('handoff.send', { link: code.link, name: 'home', key: TEST_KEY, appKey })
      t.ok(sent.ok, 'the phone sends the host, and the TV adds it')
      const received = await tv.event('handoff.received')
      t.is(received.name, 'home', 'the TV receives the host name')
      t.is(keys.normalize(received.key), keys.normalize(TEST_KEY), 'and its key, in either spelling')
      t.ok(b4a.equals(received.appKey, appKey), 'and its application key')
    } finally {
      await quiet(() => tv.close())
      await quiet(() => phone.close())
    }
  })
}))

test('vpn.start starts the front and reports its port in the vpn event, and vpn.stop closes it', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    // The port travels in the vpn event: a reply carries no port (spec/ipc.md, Reply).
    const vpn = await rig.event('vpn')
    t.ok(vpn.port > 0, 'the vpn event carries the port of the front')
    t.alike(
      vpn.addresses,
      [{ host: 'home', service: 'web', address: '198.18.0.2', name: 'web.home.internal' }],
      'and the addresses, each with its name'
    )
    const client = await socksClient(vpn.port)
    t.alike([...client.method], [5, 0], 'the front accepts the no-authentication method')
    const answer = await socksRequest(client, CMD_CONNECT, '198.18.0.2', 80)
    t.is(answer.rep, REP_SUCCEEDED, 'CONNECT to the service succeeds through the front')
    client.socket.write(b4a.from('via vpn'))
    t.is(b4a.toString(await client.read(7, 'the echo through the front')), 'via vpn', 'and the bytes come back')
    client.socket.destroy()

    const stop = await rig.request('vpn.stop', {})
    t.ok(stop.ok, 'vpn.stop replies ok')
    t.ok(await stopsListening(vpn.port), 'the front no longer listens')
  })
}))

test('the VPN DNS answers the hostnames in a service\'s origins with its VPN address', catchThrows(async (t) => {
  const origins = ['https://Photos.example', 'http://taken.example:8080', 'http://192.0.2.7', 'http://game.home.internal', 'bad']
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [
        { host: 'home', service: 'web', address: '198.18.0.2', port: 0 },
        { host: 'home', service: 'game', address: '198.18.0.3', port: 0 }
      ],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')
    t.is(vpn.addresses.length, 2, 'the vpn event lists the services, not the origins')
    const client = await socksClient(vpn.port)
    const udp = udpClient()
    try {
      const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
      const ask = async (name) => {
        udp.send(socksDatagram('198.18.0.1', 53, dnsQuery(name)), relay.bound.port)
        const answer = (await udp.next()).msg.subarray(10)
        return dnsHeader(answer).answers === 0 ? '' : [...answer.subarray(answer.length - 4)].join('.')
      }
      t.is(await ask('photos.example'), '198.18.0.2', 'an origin resolves to the address of its service')
      t.is(await ask('taken.example'), '198.18.0.2', 'and one that two services list goes to the first')
      t.is(await ask('game.home.internal'), '198.18.0.3', 'an origin takes no name away from a service')
      t.is(await ask('192.0.2.7'), '', 'an address is no name')
    } finally {
      client.socket.destroy()
      await udp.close()
    }
  }, { origins: { web: origins, game: ['http://taken.example'] } })
}))

test('vpn.start takes the services of a host that is not reached yet, and refuses those it cannot know', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    // Nobody answers for this key, so the search goes on while VPN mode starts, as it does without the app.
    const search = rig.request('connect', { ...connectBody(), host: 'away', key: 'HJK-MNP-QRS' })
    const start = await rig.request('vpn.start', {
      services: [{ host: 'away', service: 'web', address: '198.18.0.2', port: 0 }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')
    t.is(vpn.addresses[0].name, 'web.away.internal', 'the name is there before the host is')

    const unknown = await rig.request('vpn.start', {
      services: [{ host: 'nobody', service: 'web', address: '198.18.0.2', port: 0 }],
      dnsUpstream: []
    })
    t.is(unknown.code, 'HB-USAGE', 'a host the engine was not told about is refused')
    t.ok((await rig.request('connect', connectBody())).ok, 'the other host is reached')
    const missing = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'nothing', address: '198.18.0.2', port: 0 }],
      dnsUpstream: []
    })
    t.is(missing.code, 'HB-UNKNOWN-SERVICE', 'and so is a service that a reached host does not have')
    await rig.request('close', { host: 'away' })
    await search
  })
}))

test('an unknown request type replies with HB-IPC-DESYNC', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      // Type 50 is no message (spec/ipc.md, Type numbers), and the frame is type 50, id 1, with no body.
      await within(rig.engine.receive(b4a.from([50, 1])), 'the unknown frame')
      const error = await rig.event('error', (b) => b.code === 'HB-IPC-DESYNC')
      t.is(error.code, 'HB-IPC-DESYNC', 'the engine answers with the desync code')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('a datagram sent while the host session is down reaches the service once it is back', catchThrows(async (t) => {
  // The host's side of each connection is kept, so the test can drop the connection without stopping the host.
  const connections = []
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const game = portOf(reply, 'game')
    const udp = udpClient()
    try {
      udp.send('before', game)
      t.is(b4a.toString((await udp.next()).msg), 'before', 'a datagram reaches the service over the live session')

      // The host drops the connection. The engine's session goes down, and the route manager reconnects by itself.
      connections[connections.length - 1].destroy()
      await rig.event('session', (b) => b.host === 'home' && b.up === false)
      // The same source sends again while the session is down. The engine must hold the datagram until a session is
      // up, and open a fresh flow on the new session, since the old flow belongs to the dropped one.
      udp.send('after', game)
      t.is(b4a.toString((await udp.next(RECONNECT_SETTLE)).msg), 'after', 'the datagram reaches the service once the session is back')
    } finally {
      await udp.close()
    }
  }, { onStream: (socket) => connections.push(socket) })
}))

test('a VPN UDP association reaches a UDP service through a flow, and a second association works after the first closes', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'game', address: '198.18.0.3', port: portOf(reply, 'game') }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')

    const first = await socksClient(vpn.port)
    const relay = await socksRequest(first, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
    t.is(relay.rep, REP_SUCCEEDED, 'UDP ASSOCIATE succeeds')
    const client = udpClient()
    client.send(socksDatagram('198.18.0.3', 7, 'vpn'), relay.bound.port)
    const answer = await client.next()
    t.ok(b4a.equals(answer.msg.subarray(0, 10), b4a.from([0, 0, 0, 1, 198, 18, 0, 3, 0, 7])), 'the reply comes from the service address')
    t.is(b4a.toString(answer.msg.subarray(10)), 'vpn', 'and carries the echoed payload')

    // The first association ends with its control connection. A second one must work from a fresh flow.
    first.socket.destroy()
    const second = await socksClient(vpn.port)
    const relayAgain = await socksRequest(second, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
    const again = udpClient()
    again.send(socksDatagram('198.18.0.3', 7, 'again'), relayAgain.bound.port)
    t.is(b4a.toString((await again.next()).msg.subarray(10)), 'again', 'the second association gets its reply')

    second.socket.destroy()
    await client.close()
    await again.close()
  })
}))

test('the VPN front maps reject codes 3 and 4 to REP 0x05 and 0x04', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [
        { host: 'home', service: 'refused', address: '198.18.0.4', port: portOf(reply, 'refused') },
        { host: 'home', service: 'hung', address: '198.18.0.5', port: portOf(reply, 'hung') }
      ],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')

    // Each CONNECT gets its own control connection: a refused CONNECT ends its connection.
    const refusedClient = await socksClient(vpn.port)
    const refused = await socksRequest(refusedClient, CMD_CONNECT, '198.18.0.4', 80)
    t.is(refused.rep, REP_CONNECTION_REFUSED, 'a refusal (reject code 3, HB-TARGET-REFUSED) is connection refused')
    refusedClient.socket.destroy()

    const hungClient = await socksClient(vpn.port)
    const hung = await socksRequest(hungClient, CMD_CONNECT, '198.18.0.5', 80)
    t.is(hung.rep, REP_HOST_UNREACHABLE, 'a timeout (reject code 4, HB-TARGET-TIMEOUT) is host unreachable')
    hungClient.socket.destroy()
  })
}))

test('the VPN front logs through the engine logger, one line with its code and no address', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [{ host: 'home', service: 'game', address: '198.18.0.3', port: portOf(reply, 'game') }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')

    // The engine logger writes each line with console.error, so the lines are captured here.
    const lines = []
    const logError = console.error
    let client = null
    let udp = null
    try {
      console.error = (...args) => lines.push(args.map(String).join(' '))
      client = await socksClient(vpn.port)
      udp = udpClient()
      const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
      // 1200 bytes is over the 1144-byte limit of a service datagram, so the front drops it and logs the code.
      udp.send(socksDatagram('198.18.0.3', 7, b4a.alloc(1200, 1)), relay.bound.port)
      const line = await poll(() => lines.find((l) => l.includes('HB-UDP-TOO-LARGE')), 'the HB-UDP-TOO-LARGE line')
      const entry = JSON.parse(line)
      t.is(entry.level, 'warn', 'the line is a warning')
      t.is(entry.code, 'HB-UDP-TOO-LARGE', 'it carries the code')
      t.is(entry.msg, 'a datagram over the limit is dropped', 'and the front message')
      t.ok(!line.includes('198.18.0.3'), 'the line names no VPN address')
    } finally {
      console.error = logError
      if (client !== null) client.socket.destroy()
      if (udp !== null) await udp.close()
    }
  })
}))

test('the VPN DNS answers a service name with its VPN address, and a name that is no service gets SERVFAIL', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', { ...connectBody(), host: '(Living  Room)' })
    t.ok(reply.ok, 'the connect reply is ok')
    const start = await rig.request('vpn.start', {
      services: [{ host: '(Living  Room)', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
      dnsUpstream: []
    })
    t.ok(start.ok, 'vpn.start replies ok')
    const vpn = await rig.event('vpn')
    t.is(vpn.addresses[0].name, 'web.living-room.internal', 'the vpn event names the service with the host label')

    // DNS goes through UDP ASSOCIATE to 198.18.0.1 port 53 (spec/ipc.md, point 7). The service's name is
    // '<service>.<host>.internal', where the host label is the host name lowercased, each run of characters other
    // than a to z and 0 to 9 replaced by one dash, with dashes trimmed at the ends: '(Living  Room)' is living-room.
    const client = await socksClient(vpn.port)
    const udp = udpClient()
    try {
      const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
      t.is(relay.rep, REP_SUCCEEDED, 'UDP ASSOCIATE succeeds')
      udp.send(socksDatagram('198.18.0.1', 53, dnsQuery('web.living-room.internal')), relay.bound.port)
      const answer = (await udp.next()).msg.subarray(10)
      const header = dnsHeader(answer)
      t.is(header.id, 0x1234, 'the reply carries the query id')
      t.is(header.rcode, 0, 'the service name is answered without error')
      t.ok(
        b4a.equals(answer.subarray(answer.length - 4), b4a.from([198, 18, 0, 2])),
        'with the VPN address of the service, 198.18.0.2, as its A record'
      )

      // dnsUpstream is empty, so nothing is forwarded: a name that is no service gets SERVFAIL and no address.
      udp.send(socksDatagram('198.18.0.1', 53, dnsQuery('nothing.living-room.internal')), relay.bound.port)
      const other = dnsHeader((await udp.next()).msg.subarray(10))
      t.is(other.rcode, 2, 'a name that is no service gets SERVFAIL')
      t.is(other.answers, 0, 'and no answer record')
    } finally {
      client.socket.destroy()
      await udp.close()
    }
  })
}))

// The tests of HoleBridge-hb5.23.16: the reject reason, the LAN block, the IPv4 check and the connect that races a relay.

test('a reject event carries the fixed reason for its code, not the host text', catchThrows(async (t) => {
  // The fake host sends the reasons 'target refused' and 'target timed out'; the engine must send its own text.
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const refusedSocket = await within(connectTcp(portOf(reply, 'refused')), 'the local connection to refused')
    try {
      const refusal = await rig.event('reject', (b) => b.service === 'refused')
      t.is(refusal.host, 'home', 'the reject event names the host')
      t.is(refusal.code, 'HB-TARGET-REFUSED', 'with the code for reject code 3')
      t.is(refusal.reason, 'target refused the connection', 'and the fixed reason for that code, not the host text')
    } finally {
      refusedSocket.destroy()
    }
    const hungSocket = await within(connectTcp(portOf(reply, 'hung')), 'the local connection to hung')
    try {
      const timeout = await rig.event('reject', (b) => b.service === 'hung')
      t.is(timeout.code, 'HB-TARGET-TIMEOUT', 'a timeout has the code for reject code 4')
      t.is(timeout.reason, 'target did not answer in time', 'and the fixed reason for that code')
    } finally {
      hungSocket.destroy()
    }
  })
}))

test('a LAN block with a bad address keeps only its IPv4 addresses, and a connect with the kept block replies ok', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const lan = await rig.event('lan', (b) => b.host === 'home')
    t.alike(lan, { host: 'home', addresses: ['10.0.0.5'], port: 4242, discoveryPort: 0 }, 'the lan event keeps the IPv4 address and the port')
    const closed = await rig.request('close', { host: 'home' })
    t.ok(closed.ok, 'close replies ok')
    const again = await rig.request('connect', {
      ...connectBody(),
      lan: { addresses: lan.addresses, port: lan.port, discoveryPort: lan.discoveryPort }
    })
    t.ok(again.ok, 'a connect that sends the block the app kept replies ok')
  }, { lan: { addresses: ['not-an-ip', '10.0.0.5'], port: 4242 } })
}))

test('a LAN block with a port above 65535 emits no lan event', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    await delay(200) // a lan event goes out with the session, before the connect reply; the wait is a margin
    t.is(rig.messages.filter((m) => m.name === 'lan').length, 0, 'no lan event is sent')
  }, { lan: { addresses: ['10.0.0.5'], port: 70000 } })
}))

test('the lan event carries the discovery port the handshake gave', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const lan = await rig.event('lan', (b) => b.host === 'home')
    t.alike(
      lan,
      { host: 'home', addresses: ['10.0.0.5'], port: 4242, discoveryPort: 27420 },
      'the lan event carries the discovery port of the handshake'
    )
  }, { lan: { addresses: ['10.0.0.5'], port: 4242, discoveryPort: 27420 } })
}))

test('a discovery port above 65535 is sent as 0, and the lan event still goes out', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const lan = await rig.event('lan', (b) => b.host === 'home')
    t.alike(lan, { host: 'home', addresses: ['10.0.0.5'], port: 4242, discoveryPort: 0 }, 'the discovery port is 0, and the rest is kept')
  }, { lan: { addresses: ['10.0.0.5'], port: 4242, discoveryPort: 70000 } })
}))

test('a handshake without a discovery port (the layout before it) gives a lan event with discoveryPort 0', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const lan = await rig.event('lan', (b) => b.host === 'home')
    t.alike(lan, { host: 'home', addresses: ['10.0.0.5'], port: 4242, discoveryPort: 0 }, 'the discovery port is 0, which means unknown')
  }, { lan: { addresses: ['10.0.0.5'], port: 4242 } })
}))

test('a leading zero in an IPv4 address is refused: a VPN address, a DNS server and a LAN address', catchThrows(async (t) => {
  await withEngine(async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const service = (address) => [{ host: 'home', service: 'web', address, port: portOf(reply, 'web') }]

    const zero = await rig.request('vpn.start', { services: service('198.18.00.2'), dnsUpstream: [] })
    t.is(zero.code, 'HB-USAGE', 'vpn.start with the VPN address 198.18.00.2 replies HB-USAGE')
    const dns = await rig.request('vpn.start', { services: service('198.18.0.2'), dnsUpstream: ['08.8.8.8'] })
    t.is(dns.code, 'HB-USAGE', 'vpn.start with the DNS server 08.8.8.8 replies HB-USAGE')
    for (const bad of ['127.0.0.1:0', '127.0.0.1:65536', '127.0.0.1:', '[::1]:53', 'fe80::1']) {
      const refused = await rig.request('vpn.start', { services: service('198.18.0.2'), dnsUpstream: [bad] })
      t.is(refused.code, 'HB-USAGE', `vpn.start with the DNS server ${bad} replies HB-USAGE`)
    }
    const local = await rig.request('vpn.start', { services: service('198.18.0.2'), dnsUpstream: ['127.0.0.1:5353'] })
    t.ok(local.ok, 'vpn.start with the DNS server 127.0.0.1:5353 replies ok')
    const valid = await rig.request('vpn.start', { services: service('198.18.0.2'), dnsUpstream: ['8.8.8.8'] })
    t.ok(valid.ok, 'vpn.start with 198.18.0.2 and the DNS server 8.8.8.8 still replies ok')
    await rig.request('vpn.stop', {})
  })

  await withEngine(async ({ rig }) => {
    const bad = await rig.request('connect', { ...connectBody(), lan: { addresses: ['010.0.0.1'], port: 5, discoveryPort: 0 } })
    t.is(bad.code, 'HB-USAGE', 'connect with the LAN address 010.0.0.1 replies HB-USAGE')
  })
}))

test('a connect and a relay request sent together: the connect is not refused with HB-ENGINE-DOWN', catchThrows(async (t) => {
  await withHost(async ({ testnet }) => {
    const rig = startRig(testnet)
    try {
      // Both frames go to the engine in the same tick, the connect first and without waiting for its reply.
      const connecting = rig.request('connect', connectBody())
      connecting.catch(noop)
      const relay = await rig.request('relay', { key: '', appKey: b4a.alloc(32) })
      t.ok(relay.ok, 'the relay reply is ok')
      const reply = await connecting
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(reply.code, '', 'and carries no code')
      t.is(reply.route, 'direct', 'the route is direct, on the DHT the relay request made')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

// SERVICE_CAP is the most services a host may hold (docs/architecture.md, Limits). numbered(n) are n valid service names,
// svc-1 to svc-n, in the order the host sends them.
const SERVICE_CAP = 64
const numbered = (n) => Array.from({ length: n }, (_, i) => `svc-${i + 1}`)

// withServicesHost runs fn with a testnet, a fake host that sends one TCP service per name (each to the echo server, so a
// bound port reaches it), and an engine on the testnet. Every resource is closed afterwards, also when fn throws.
async function withServicesHost(names, fn) {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    let host = null
    let rig = null
    try {
      const services = names.map((name) => ({ name, kind: 'tcp', target: { port: echo.port } }))
      host = await createFakeHost({ testnet, key: TEST_KEY, appKey, services })
      rig = startRig(testnet)
      await fn({ rig })
    } finally {
      if (rig !== null) await quiet(() => rig.close())
      if (host !== null) await quiet(() => host.close())
      await quiet(() => echo.close())
    }
  })
}

// logLines runs fn and returns the lines the engine's logger wrote to console.error while it ran.
async function logLines(fn) {
  const lines = []
  const consoleError = console.error
  console.error = (line) => {
    lines.push(String(line))
  }
  try {
    await fn()
  } finally {
    console.error = consoleError
  }
  return lines
}

// quietHost is withServicesHost with the engine's log lines kept out of the test output. The tests that check the log use
// logLines around withServicesHost instead.
function quietHost(names, fn) {
  return logLines(() => withServicesHost(names, fn))
}

test('a host that sends 70 services gets 64 bound, the first 64 in its order', catchThrows(async (t) => {
  const names = numbered(70)
  await quietHost(names, async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const kept = names.slice(0, SERVICE_CAP)
    t.alike(reply.services.map((s) => s.name), kept, 'the reply lists the first 64 services, in the host order')
    t.alike(reply.ports.map((p) => p.service).sort(), [...kept].sort(), 'a port is bound for each of the 64 and for no other')
    t.ok(reply.ports.every((p) => p.port > 0), 'each bound port is a real port')
    const services = await rig.event('services', (b) => b.host === 'home')
    t.is(services.list.length, SERVICE_CAP, 'the services event lists 64 services')
    t.alike(services.ports, reply.ports, 'and the ports bound for them')
  })
}))

test('a service name that fails the service-name rule is dropped at the handshake', catchThrows(async (t) => {
  const bad = ['Web', '-edge', 'under_score', 'dot.name', 'a'.repeat(33)]
  const kept = ['web', 'game', 'a'.repeat(32), '9lives']
  await quietHost(['web', ...bad, 'game', 'a'.repeat(32), '9lives'], async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    t.alike(reply.services.map((s) => s.name), kept, 'the reply lists only the names that pass the rule, in order')
    t.alike(reply.ports.map((p) => p.service).sort(), [...kept].sort(), 'a port is bound for each kept service and for no dropped name')
    const services = await rig.event('services', (b) => b.host === 'home')
    t.alike(services.list.map((s) => s.name), kept, 'the services event lists the same names')
  })
}))

test('dropped service names do not count toward the 64: the first 64 valid services are kept', catchThrows(async (t) => {
  const bad = ['Web', '-edge', 'under_score']
  await quietHost([...bad, ...numbered(70)], async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    t.alike(reply.services.map((s) => s.name), numbered(SERVICE_CAP), 'the reply lists svc-1 to svc-64')
    t.is(portOf(reply, 'svc-65'), 0, 'svc-65 is past the cap and has no port')
  })
}))

test('listeners are bound only for the kept services: a kept port reaches its service', catchThrows(async (t) => {
  await quietHost(numbered(70), async ({ rig }) => {
    const reply = await rig.request('connect', connectBody())
    t.ok(reply.ok, 'the connect reply is ok')
    const echoed = await echoTcp(portOf(reply, 'svc-64'), 'kept, the 64th')
    t.is(echoed, 'kept, the 64th', 'the 64th service, the last kept, is reached through its port')
    t.is(portOf(reply, 'svc-65'), 0, 'the first dropped service has no port, so no listener')
  })
}))

test('a host past the cap, with a bad name, makes the engine log HB-LIMIT-REACHED once, with the code and no name', catchThrows(async (t) => {
  const lines = await logLines(() =>
    withServicesHost(['Web', ...numbered(70)], async ({ rig }) => {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      await rig.event('services', (b) => b.host === 'home')
    })
  )
  t.is(lines.filter((line) => line.includes('HB-LIMIT-REACHED')).length, 1, 'HB-LIMIT-REACHED is logged once for the host')
  t.ok(lines.every((line) => !line.includes('svc-') && !line.includes('Web')), 'no log line names a service')
}))

test('a host within the cap, with valid names, logs no HB-LIMIT-REACHED', catchThrows(async (t) => {
  const lines = await logLines(() =>
    withServicesHost(numbered(SERVICE_CAP), async ({ rig }) => {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      await rig.event('services', (b) => b.host === 'home')
    })
  )
  t.is(lines.filter((line) => line.includes('HB-LIMIT-REACHED')).length, 0, 'nothing is dropped, so nothing is logged')
}))

// The tests of HoleBridge-hb5.23.13: the LAN search that connect's lan block drives (lib/engine.js lanSearch).

// lanKeyOf is the LAN probe key of TEST_KEY: the key the probes are MACed with, and the responder checks them with.
async function lanKeyOf() {
  return (await keys.derive(TEST_KEY, appKey)).lan
}

// lanConnectBody is connectBody with a lan block: the host's LAN address, its LAN TCP port and its discovery port.
function lanConnectBody(lanPort, discoveryPort) {
  return { ...connectBody(), lan: { addresses: ['127.0.0.1'], port: lanPort, discoveryPort } }
}

// encodeReply(lanKey, nonce, port) is the 64-byte reply the Go responder sends (internal/lan/probe.go EncodeReply; the bytes
// are in docs/architecture.md, Probe and reply bytes): magic HBLANR1, version 1, the probe's nonce, the LAN TCP port as a
// uint16 at bytes 24 and 25, zeros, and the MAC over bytes 0 to 31. lib/lan-probe.js has verifyReply but no encoder.
function encodeReply(lanKey, nonce, port) {
  const out = b4a.alloc(64)
  out.set(b4a.from('HBLANR1'), 0)
  out[7] = 1
  out.set(nonce, 8)
  out[24] = port & 0xff
  out[25] = port >>> 8
  const mac = b4a.alloc(32)
  sodium.crypto_generichash(mac, out.subarray(0, 32), lanKey)
  out.set(mac, 32)
  return out
}

// startLanResponder is a LAN responder on 127.0.0.1. It answers a probe of 256 bytes whose MAC is right under lanKey, with
// the reply that gives tcpPort, and no other probe. A probe is checked by encoding it again under lanKey (encodeProbe) and
// comparing the bytes. answered() counts the replies sent.
function startLanResponder(lanKey, tcpPort) {
  const socket = udx.createSocket()
  let answered = 0
  socket.on('error', noop)
  socket.on('message', (msg, from) => {
    if (msg.length !== 256) return
    const nonce = msg.subarray(8, 24)
    const sentAt = Number(new DataView(msg.buffer, msg.byteOffset, msg.byteLength).getBigUint64(24, true))
    if (!b4a.equals(encodeProbe(lanKey, nonce, sentAt), msg)) return
    answered++
    socket.trySend(encodeReply(lanKey, nonce, tcpPort), from.port, from.host)
  })
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    answered: () => answered,
    close: () => quiet(() => socket.close())
  }
}

test('a LAN search finds the host by its signed probe, and the connect route is lan', catchThrows(async (t) => {
  const lanKey = await lanKeyOf()
  await withEngine(async ({ rig, host }) => {
    const responder = startLanResponder(lanKey, host.lanPort)
    try {
      const reply = await rig.request('connect', lanConnectBody(host.lanPort, responder.port))
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(reply.route, 'lan', 'the route is lan: the probe found the host and the LAN session came up')
      t.ok(responder.answered() > 0, 'the responder answered a probe with the right MAC')
      t.is(await echoTcp(portOf(reply, 'web'), 'over the lan'), 'over the lan', 'a service answers through its port over the LAN')
    } finally {
      await responder.close()
    }
  }, { lan: true })
}))

test('a discovery port of 0 makes no LAN search: no UDP socket is made, so no probe is sent', catchThrows(async (t) => {
  let sockets = 0
  await withHost(async ({ testnet, host }) => {
    const rig = startRig(testnet, {
      socketFactory: () => {
        sockets++
        return udx.createSocket()
      }
    })
    try {
      const reply = await rig.request('connect', lanConnectBody(host.lanPort, 0))
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(reply.route, 'direct', 'the route is direct: the search was skipped and the DHT route answered')
      t.is(sockets, 0, 'the search made no UDP socket, so it sent no probe')
    } finally {
      await quiet(() => rig.close())
    }
  }, { lan: true })
}))

test('the LAN search puts the lanKey in no log line, no event and no frame', catchThrows(async (t) => {
  const lanKey = await lanKeyOf()
  const lanHex = b4a.toString(lanKey, 'hex')
  let frames = []
  const lines = await logLines(() =>
    withEngine(async ({ rig, host }) => {
      const responder = startLanResponder(lanKey, host.lanPort)
      try {
        const reply = await rig.request('connect', lanConnectBody(host.lanPort, responder.port))
        t.is(reply.route, 'lan', 'the search ran, and the route is lan')
        const lan = await rig.event('lan', (b) => b.host === 'home')
        t.alike(lan.addresses, ['127.0.0.1'], 'the lan event is sent, with the host address')
      } finally {
        await responder.close()
      }
      // The frames are checked as bytes, so the key shows up whatever its encoding.
      frames = rig.raw.map((frame) => b4a.toString(frame, 'hex'))
    }, { lan: true })
  )
  t.ok(frames.length > 0, 'the engine sent frames to check')
  t.ok(frames.every((text) => !text.includes(lanHex)), 'no frame carries the lanKey, so no event or reply does')
  t.ok(lines.every((line) => !line.includes(lanHex)), 'no log line carries the lanKey')
  t.ok(lines.every((line) => !line.includes(TEST_KEY)), 'and no log line carries the typed key')
}))

// inertSocket is a UDP socket that sends nothing, so a search on it reaches no host. It counts the probes it is asked to
// send, and records close(). Like udx-native, close() finishes after 30 ms, and only then is the socket closed, so a
// caller that does not wait for close() can be caught.
function inertSocket() {
  return {
    closed: false,
    probes: 0,
    bind() {},
    on() {
      return this
    },
    trySend() {
      this.probes++
    },
    close() {
      return new Promise((resolve) => {
        setTimeout(() => {
          this.closed = true
          resolve()
        }, 30)
      })
    }
  }
}

test('close during a LAN search closes the search sockets before it resolves and sends no more probes', catchThrows(async (t) => {
  const made = []
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet, {
      socketFactory: () => {
        const socket = inertSocket()
        made.push(socket)
        return socket
      }
    })
    try {
      // The connect reply comes when a route is chosen, which is after the search, so the reply is not awaited.
      rig.engine.receive(ipc.encode({ name: 'connect', id: 1, body: lanConnectBody(4242, 27420) })).catch(noop)
      await poll(() => made.length > 0, 'the first search socket')
      const started = Date.now()
      await within(rig.close(), 'engine close', 5000)
      t.ok(Date.now() - started < 1000, 'close resolves at once: the search stops, it does not run out its probe window')
      t.ok(made.every((s) => s.closed), 'every search socket is closed when close resolves')
      const sockets = made.length
      const probes = made.reduce((n, s) => n + s.probes, 0)
      await delay(1500)
      t.is(made.length, sockets, 'no socket is made after close')
      t.is(made.reduce((n, s) => n + s.probes, 0), probes, 'no probe is sent after close')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('close during the key derivation opens no socket', catchThrows(async (t) => {
  const made = []
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet, {
      socketFactory: () => {
        const socket = inertSocket()
        made.push(socket)
        return socket
      }
    })
    try {
      rig.engine.receive(ipc.encode({ name: 'connect', id: 1, body: lanConnectBody(4242, 27420) })).catch(noop)
      // Key derivation (Argon2id) takes far longer than 10 ms, so close lands while it runs.
      await delay(10)
      await within(rig.close(), 'engine close', 5000)
      await delay(1500)
      t.is(made.length, 0, 'the search made no socket after close, so it sent no probe')
    } finally {
      await quiet(() => rig.close())
    }
  })
}))

test('a LAN block from the handshake drives the next search of the same engine run', catchThrows(async (t) => {
  const lanKey = await lanKeyOf()
  // TCP port 1: the LAN dial is refused at once, so the DHT takes over after a successful probe.
  const responder = startLanResponder(lanKey, 1)
  // The host's side of each connection is kept, so the test can drop the connection without stopping the host.
  const connections = []
  try {
    await withEngine(async ({ rig }) => {
      // connect carries an empty lan block, so the first search has no LAN address to probe.
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(reply.route, 'direct', 'the route is direct: the DHT answered')
      await rig.event('lan', (b) => b.host === 'home')
      t.is(responder.answered(), 0, 'nothing is probed before the drop')

      // The host drops the connection. The engine reconnects by itself, and the search of that reconnect must use the
      // LAN block the handshake sent: its addresses and its discovery port.
      connections[connections.length - 1].destroy()
      await rig.event('session', (b) => b.host === 'home' && b.up === false)
      await poll(() => responder.answered() > 0, 'a probe on the discovery port after the reconnect', RECONNECT_SETTLE)
      t.ok(responder.answered() > 0, 'the reconnect search probed the LAN address the handshake reported')
    }, {
      onStream: (socket) => connections.push(socket),
      lan: { addresses: ['127.0.0.1'], port: 4242, discoveryPort: responder.port }
    })
  } finally {
    await responder.close()
  }
}))

test('a LAN port of 0 makes no LAN search, even with a discovery port', catchThrows(async (t) => {
  let sockets = 0
  await withHost(async ({ testnet }) => {
    // The socket factory counts the sockets a search asks for, and returns an inert socket, so no probe can leave the
    // machine even if a search runs.
    const rig = startRig(testnet, {
      socketFactory: () => {
        sockets++
        return inertSocket()
      }
    })
    try {
      const reply = await rig.request('connect', { ...connectBody(), lan: { addresses: ['127.0.0.1'], port: 0, discoveryPort: 27420 } })
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(reply.route, 'direct', 'the route is direct: the search was skipped and the DHT route answered')
      t.is(sockets, 0, 'the search made no UDP socket, so it sent no probe')
    } finally {
      await quiet(() => rig.close())
    }
  }, { lan: true })
}))

// The tests of HoleBridge-9be.1: createEngine's dnsSocketFactory, the socket the VPN DNS forwards its queries on (lib/engine.js).
test('createEngine hands dnsSocketFactory to the VPN DNS, and without it the VPN DNS keeps its own socket factory', catchThrows(async (t) => {
  const { VpnDns } = require('../lib/vpn-dns.js')
  const handle = VpnDns.prototype.handle
  const seen = [] // the socketFactory of the VpnDns that handled each query
  VpnDns.prototype.handle = function (query) {
    seen.push(this.socketFactory)
    return handle.call(this, query)
  }
  // The factory's sockets send port 53 to a UDP echo on 127.0.0.1, which answers each query with itself (the id matches).
  const echo = createUdpEcho()
  let made = 0
  const factory = () => {
    made++
    const socket = udx.createSocket()
    const send = socket.send.bind(socket)
    socket.send = (payload, port, host) => send(payload, port === 53 ? echo.port : port, host)
    return socket
  }
  try {
    await withHost(async ({ testnet }) => {
      const rig = startRig(testnet, { dnsSocketFactory: factory })
      const udp = udpClient()
      let client = null
      try {
        const reply = await rig.request('connect', connectBody())
        t.ok(reply.ok, 'the connect reply is ok')
        await rig.request('vpn.start', {
          services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
          dnsUpstream: ['127.0.0.1']
        })
        const vpn = await rig.event('vpn')
        client = await socksClient(vpn.port)
        const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
        udp.send(socksDatagram('198.18.0.1', 53, dnsQuery('example.com')), relay.bound.port)
        const answer = (await udp.next()).msg.subarray(10)
        t.ok(made > 0, 'a forwarded query went out on a socket that dnsSocketFactory made')
        t.is(seen[seen.length - 1], factory, 'the VPN DNS takes dnsSocketFactory as its socketFactory')
        t.is(dnsHeader(answer).id, 0x1234, 'and the echo of the query comes back through it')
      } finally {
        if (client !== null) client.socket.destroy()
        await udp.close()
        await quiet(() => rig.close())
      }
    })

    // Without the seam, the VPN DNS keeps its own socket factory, which is not the test's. No query leaves the machine here:
    // a name of a configured service is answered locally, and dnsUpstream is empty.
    await withHost(async ({ testnet }) => {
      const rig = startRig(testnet)
      const udp = udpClient()
      let client = null
      try {
        const reply = await rig.request('connect', connectBody())
        await rig.request('vpn.start', {
          services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
          dnsUpstream: []
        })
        const vpn = await rig.event('vpn')
        client = await socksClient(vpn.port)
        const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
        udp.send(socksDatagram('198.18.0.1', 53, dnsQuery('web.home.internal')), relay.bound.port)
        await udp.next()
        const own = seen[seen.length - 1]
        t.ok(typeof own === 'function' && own !== factory, 'without dnsSocketFactory the VPN DNS keeps its default socket factory')
      } finally {
        if (client !== null) client.socket.destroy()
        await udp.close()
        await quiet(() => rig.close())
      }
    })
  } finally {
    VpnDns.prototype.handle = handle
    await quiet(() => echo.close())
  }
}))

// The tests of the review fix to HoleBridge-9be.1: createEngine's localAddresses, the addresses the handoff listener takes
// (lib/engine.js). They need no network interface, so they run on every machine.
test('createEngine hands localAddresses to the handoff listener, and an empty list gives HB-HANDOFF-UNREACHABLE', catchThrows(async (t) => {
  const { parseLink } = require('../lib/handoff.js')
  await withTestnet(async ({ testnet }) => {
    const rig = startRig(testnet, { localAddresses: () => ['127.0.0.1'] })
    try {
      t.ok((await rig.request('handoff.listen', {})).ok, 'handoff.listen replies ok')
      const code = await rig.event('handoff.code')
      t.alike(parseLink(code.link).addresses, ['127.0.0.1'], 'the code lists the address that localAddresses gave, and no other')
    } finally {
      await quiet(() => rig.close())
    }
    const none = startRig(testnet, { localAddresses: () => [] })
    try {
      const reply = await none.request('handoff.listen', {})
      t.is(reply.ok, false, 'with no address handoff.listen is not ok')
      t.is(reply.code, 'HB-HANDOFF-UNREACHABLE', 'and it replies HB-HANDOFF-UNREACHABLE')
      t.ok(!none.messages.some((m) => m.name === 'handoff.code'), 'and no handoff code is shown')
    } finally {
      await quiet(() => none.close())
    }
  })
}))
