// Tests for a services push in the engine (HoleBridge-79h.7): when a connected host sends its new service list
// (protocol message 8, after a reload), the engine binds local ports for the new services, closes the ports of the
// removed ones (their open connections stay), keeps the flows of unchanged UDP services, checks the list like a
// handshake's, and emits a services event. They drive the engine with frames (lib/ipc.js) against the fake host
// (test/helpers/fake-host.js) on a hyperdht testnet. The helpers are copies of the ones in engine-edge.test.js.
const test = require('brittle')
const b4a = require('b4a')
const createTestnet = require('hyperdht/testnet')
const TCP = require('bare-tcp')
const UDX = require('udx-native')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const ipc = require('../lib/ipc.js')
const { createEngine } = require('../lib/engine.js')

// SETTLE bounds each wait, REQUEST_SETTLE a request, which can wait for a DHT connect.
const SETTLE = 15000
const REQUEST_SETTLE = 30000

const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'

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

// connectBody is the connect request for the test host. The app knows no LAN address for it, so the route is direct.
function connectBody(ports = []) {
  return { host: 'home', key: TEST_KEY, appKey, lan: { addresses: [], port: 0, discoveryPort: 0 }, ports, bind: '127.0.0.1', identity: '', pin: '' }
}

// portOf is the local port the connect reply bound for a service.
function portOf(reply, service) {
  const entry = reply.ports.find((p) => p.service === service)
  return entry ? entry.port : 0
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

// createUdpEcho starts a UDP server on 127.0.0.1 that sends back every datagram it gets. sources is the source port of
// each datagram, in order: the fake host opens one socket for each flow, so a new source port means a new flow.
function createUdpEcho() {
  const socket = udx.createSocket()
  const sources = []
  socket.on('error', noop)
  socket.on('message', (msg, from) => {
    sources.push(from.port)
    socket.trySend(msg, from.port, from.host)
  })
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    sources,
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

// services is the host's first service list: echo (tcp) and web (http) at the TCP echo, dns (udp) at the UDP echo.
function services(echo, udpEcho) {
  return [
    { name: 'echo', kind: 'tcp', target: { port: echo.port } },
    { name: 'web', kind: 'http', target: { port: echo.port } },
    { name: 'dns', kind: 'udp', target: { port: udpEcho.port } }
  ]
}

// withEngine runs fn with a testnet, a fake host serving services, an engine connected to it (reply is the connect
// reply) and the echo servers. Every resource is closed afterwards.
async function withEngine(fn) {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const udpEcho = createUdpEcho()
    let host = null
    let rig = null
    try {
      host = await createFakeHost({ testnet, key: TEST_KEY, appKey, services: services(echo, udpEcho) })
      rig = startRig(testnet)
      const reply = await rig.request('connect', connectBody())
      if (!reply.ok) throw new Error('the connect failed')
      await fn({ host, rig, reply, echo, udpEcho })
    } finally {
      if (rig !== null) await quiet(() => rig.close())
      if (host !== null) await quiet(() => host.close())
      await quiet(() => udpEcho.close())
      await quiet(() => echo.close())
    }
  })
}

// pushedPort is the port a services event bound for a service, or 0.
function pushedPort(event, service) {
  const entry = event.ports.find((p) => p.service === service)
  return entry ? entry.port : 0
}

const names = (event) => event.list.map((s) => s.name)

test('a services push adds a local port for the new service and emits a services event', catchThrows(async (t) => {
  await withEngine(async ({ host, rig, echo, udpEcho }) => {
    host.pushServices([...services(echo, udpEcho), { name: 'extra', kind: 'tcp', target: { port: echo.port } }])
    const event = await rig.event('services', (b) => b.host === 'home' && b.list.some((s) => s.name === 'extra'))
    t.alike(names(event), ['echo', 'web', 'dns', 'extra'], 'the services event lists the new service after the others')
    const port = pushedPort(event, 'extra')
    t.ok(port > 0, 'a local port is bound for extra')
    t.is(await echoTcp(port, 'hello extra'), 'hello extra', 'a connection to that port reaches the service')
  })
}))

test('a push that removes a service closes its local port and keeps its open connection', catchThrows(async (t) => {
  await withEngine(async ({ host, rig, reply, echo, udpEcho }) => {
    const webPort = portOf(reply, 'web')
    const open = await within(connectTcp(webPort), 'the connection to web')
    try {
      const reader = byteReader(open)
      open.write(b4a.from('one'))
      t.is(b4a.toString(await reader.read(3, 'the first echo')), 'one', 'the connection to web is open')
      host.pushServices(services(echo, udpEcho).filter((s) => s.name !== 'web'))
      const event = await rig.event('services', (b) => b.host === 'home' && !b.list.some((s) => s.name === 'web'))
      t.alike(names(event), ['echo', 'dns'], 'the services event no longer lists web')
      t.is(pushedPort(event, 'web'), 0, 'no port is listed for web')
      t.ok(await stopsListening(webPort), 'a new connection to the old web port is refused')
      open.write(b4a.from('two'))
      t.is(b4a.toString(await reader.read(3, 'the echo after the push')), 'two', 'the open connection still carries bytes')
    } finally {
      open.destroy()
    }
  })
}))

test('a push adds a UDP service, and a flow of an unchanged UDP service survives it', catchThrows(async (t) => {
  await withEngine(async ({ host, rig, reply, echo, udpEcho }) => {
    const dnsPort = portOf(reply, 'dns')
    const udp = udpClient()
    try {
      udp.send('ping', dnsPort)
      const first = await udp.next()
      t.is(b4a.toString(first.msg), 'ping', 'a datagram to dns comes back')
      t.is(udpEcho.sources.length, 1, 'the service saw one datagram')

      host.pushServices([...services(echo, udpEcho), { name: 'ntp', kind: 'udp', target: { port: udpEcho.port } }])
      const event = await rig.event('services', (b) => b.host === 'home' && b.list.some((s) => s.name === 'ntp'))
      const ntpPort = pushedPort(event, 'ntp')
      t.ok(ntpPort > 0, 'a local port is bound for ntp')
      t.is(pushedPort(event, 'dns'), dnsPort, 'dns keeps its port')

      udp.send('again', dnsPort)
      const second = await udp.next()
      t.is(b4a.toString(second.msg), 'again', 'a datagram to dns still comes back')
      t.is(second.from.port, dnsPort, 'from the same local socket')
      t.is(udpEcho.sources[1], udpEcho.sources[0], 'through the same flow: the host used the same socket')

      udp.send('time', ntpPort)
      t.is(b4a.toString((await udp.next()).msg), 'time', 'a datagram to ntp comes back')
    } finally {
      await udp.close()
    }
  })
}))

test('a push is checked like a handshake: a bad name is left out and the list is capped at 64', catchThrows(async (t) => {
  await withEngine(async ({ host, rig, echo }) => {
    const valid = Array.from({ length: 70 }, (_, i) => ({
      name: 'svc' + String(i).padStart(2, '0'),
      kind: 'tcp',
      target: { port: echo.port }
    }))
    host.pushServices([{ name: 'Bad Name!', kind: 'tcp', target: { port: echo.port } }, ...valid])
    const event = await rig.event('services', (b) => b.host === 'home' && b.list.some((s) => s.name === 'svc00'))
    t.alike(names(event), valid.slice(0, 64).map((s) => s.name), 'the event lists the first 64 valid services only')
    t.is(event.ports.length, 64, 'a port for each of them')
    t.absent(event.ports.some((p) => p.service === 'Bad Name!'), 'no port for the bad name')
  })
}))
