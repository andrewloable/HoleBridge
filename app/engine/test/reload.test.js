// Tests for applying a services push in the app engine. After a reload the host sends its new service list on a live
// connection, as message 8 (docs/architecture.md, Messages; the host side is internal/host/reload.go). The connection
// layer (lib/connect.js, applyServices) replaces the HostSession's list and emits 'services' with it. The engine then
// sets its local listeners (lib/listeners.js) from that list, which the tests do here as the engine will.
// Each test runs a testnet, a fake host (test/helpers/fake-host.js, pushServices) and connectDirect with the typed test
// key and the test application key from spec/vectors. Until the IMPL task (HoleBridge-79h.4) lands, applyServices
// throws 'not implemented' when the push arrives: the connection closes with that error, and each test fails for that
// reason. catchThrows keeps one failing test from ending the run.
const test = require('brittle')
const b4a = require('b4a')
const DHT = require('hyperdht')
const createTestnet = require('hyperdht/testnet')
const TCP = require('bare-tcp')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const { connectDirect } = require('../lib/connect.js')
const { Listeners } = require('../lib/listeners.js')
const protocol = require('../lib/protocol.js')

// SETTLE bounds each wait, so a step that never finishes fails its test with a message.
const SETTLE = 10000

// The application key and the typed test key of the first derivation vector, as connect.test.js uses them.
const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'

// KIND_NAME maps a handshake kind number back to its name ('tcp', 'http'), the kind form lib/listeners.js takes.
const KIND_NAME = Object.fromEntries(Object.entries(protocol.KIND).map(([name, n]) => [n, name]))

// within rejects if promise has not settled within SETTLE, so a step that never finishes fails its test.
function within(promise, what) {
  let timer
  const timeout = new Promise((resolve, reject) => {
    timer = setTimeout(() => reject(new Error(`${what} did not finish within ${SETTLE} ms`)), SETTLE)
  })
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer))
}

// catchThrows runs a test body so that a throw fails only that test. brittle ends the whole run when a body
// throws, and applyServices throws 'not implemented' until the IMPL task lands.
function catchThrows(fn) {
  return async (t) => {
    try {
      await fn(t)
    } catch (err) {
      t.fail(err.message)
    }
  }
}

// withHost runs fn with a fake host on a testnet, serving services, and stops everything afterwards.
async function withHost(services, fn) {
  const testnet = await createTestnet(5)
  try {
    const dht = new DHT({ bootstrap: testnet.bootstrap })
    try {
      await dht.fullyBootstrapped()
      const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey, services })
      try {
        return await fn({ dht, fake })
      } finally {
        await fake.close()
      }
    } finally {
      await dht.destroy()
    }
  } finally {
    await testnet.destroy()
  }
}

// recordServers records the TCP servers made while it is installed, so that a test can close one that the code under
// test left bound. Listeners forgets a removed service before it closes its server, so listeners.close() cannot reach a
// server that stayed bound, and that server keeps the Bare event loop alive: the run then hangs after the failing
// assertion instead of ending with a summary. restore() puts TCP.createServer back; closeAll() closes every recorded
// server (close is a no-op on one that is closed or closing).
function recordServers() {
  const created = []
  const createServer = TCP.createServer
  TCP.createServer = function (...args) {
    const server = createServer.apply(this, args)
    created.push(server)
    return server
  }
  return {
    restore: () => {
      TCP.createServer = createServer
    },
    closeAll: () => {
      for (const server of created) server.close()
    }
  }
}

// listedFrom turns a services list (the handshake's form) into the { name, kind, port } entries lib/listeners.js takes.
function listedFrom(list) {
  return list.map((s) => ({ name: s.name, kind: KIND_NAME[s.kind], port: s.port }))
}

// names returns the service names of a list, in order.
function names(list) {
  return list.map((s) => s.name)
}

// nextServices resolves with the list of the next services event of conn. It rejects when the connection closes
// first, with the error the close carries: in the stub state, the 'not implemented' that applyServices throws.
function nextServices(conn) {
  return new Promise((resolve, reject) => {
    conn.on('services', resolve)
    conn.on('close', (err) => reject(err || new Error('the connection closed before a services event')))
  })
}

// connectLocal opens a TCP connection to 127.0.0.1:port and resolves with the socket once it is connected.
function connectLocal(port) {
  return within(
    new Promise((resolve, reject) => {
      const socket = TCP.createConnection(port, '127.0.0.1', () => resolve(socket))
      socket.once('error', reject)
    }),
    `a connection to port ${port}`
  )
}

// echoed writes text to socket and resolves with the bytes the socket reads back, as a string, once as many have come.
function echoed(socket, text) {
  return within(
    new Promise((resolve, reject) => {
      const parts = []
      let size = 0
      const want = b4a.byteLength(text)
      socket.on('data', (chunk) => {
        parts.push(chunk)
        size += chunk.byteLength
        if (size >= want) resolve(b4a.toString(b4a.concat(parts)))
      })
      socket.once('error', reject)
      socket.once('close', () => reject(new Error('the socket closed before its echo arrived')))
      socket.write(text)
    }),
    `the echo of ${text}`
  )
}

test('a services push from the host adds a listener for the new service and emits a services event', catchThrows(async (t) => {
  const echo = await createEchoServer()
  const web = await createEchoServer()
  try {
    await withHost([{ name: 'echo', kind: 'tcp', target: { port: echo.port } }], async ({ dht, fake }) => {
      const conn = await within(connectDirect({ dht, key: TEST_KEY, appKey }), 'connectDirect')
      const listeners = new Listeners({ open: (name) => conn.open(name), bind: '127.0.0.1' })
      let socket = null
      try {
        await within(listeners.set(listedFrom(conn.services), {}), 'the listeners of the handshake')

        const pushed = nextServices(conn)
        fake.pushServices([
          { name: 'echo', kind: 'tcp', target: { port: echo.port }, origins: ['https://echo.example'] },
          { name: 'web', kind: 'http', target: { port: web.port }, origins: ['https://web.example'] }
        ])
        const list = await within(pushed, 'the services event')
        const want = [
          { name: 'echo', kind: protocol.KIND.tcp, port: echo.port, origins: ['https://echo.example'] },
          { name: 'web', kind: protocol.KIND.http, port: web.port, origins: ['https://web.example'] }
        ]

        t.alike(list, want, 'the event carries the pushed entries in full, with the changed origins of echo')
        t.alike(conn.services, want, 'the session replaces its service list with them')
        t.alike(names(list), ['echo', 'web'], 'the event lists the new service with the old ones')
        t.alike(names(conn.services), ['echo', 'web'], 'the session replaces its service list')
        t.is(list.find((s) => s.name === 'web').kind, protocol.KIND.http, 'web keeps its kind')

        await within(listeners.set(listedFrom(list), {}), 'the listeners of the push')
        const listener = listeners.address('web')
        t.ok(listener, 'web has a listener')
        socket = await connectLocal(listener.port)
        t.is(await echoed(socket, 'hello web'), 'hello web', 'the new listener reaches the new service')
      } finally {
        if (socket) socket.destroy()
        await listeners.close()
        conn.destroy()
      }
    })
  } finally {
    await echo.close()
    await web.close()
  }
}))

test('a removed service loses its listener and its open stream keeps carrying bytes', catchThrows(async (t) => {
  const echo = await createEchoServer()
  const web = await createEchoServer()
  try {
    const services = [
      { name: 'echo', kind: 'tcp', target: { port: echo.port } },
      { name: 'web', kind: 'http', target: { port: web.port } }
    ]
    await withHost(services, async ({ dht, fake }) => {
      const conn = await within(connectDirect({ dht, key: TEST_KEY, appKey }), 'connectDirect')
      const listeners = new Listeners({ open: (name) => conn.open(name), bind: '127.0.0.1' })
      // Installed after the echo servers exist, so that only the servers of Listeners are recorded.
      const servers = recordServers()
      let socket = null
      try {
        await within(listeners.set(listedFrom(conn.services), {}), 'the listeners of the handshake')
        const webPort = listeners.address('web').port
        socket = await connectLocal(webPort)
        t.is(await echoed(socket, 'before'), 'before', 'the stream to web carries bytes before the push')

        const pushed = nextServices(conn)
        fake.pushServices([{ name: 'echo', kind: 'tcp', target: { port: echo.port } }])
        const list = await within(pushed, 'the services event')

        t.alike(names(list), ['echo'], 'the event no longer lists web')
        t.alike(names(conn.services), ['echo'], 'the session drops web from its service list')
        await within(listeners.set(listedFrom(list), {}), 'the listeners of the push')
        t.is(listeners.address('web'), null, 'the listener of web is closed')
        const refused = await within(
          new Promise((resolve) => {
            const probe = TCP.createConnection(webPort, '127.0.0.1', () => {
              probe.destroy()
              resolve(null)
            })
            probe.once('error', (err) => resolve(err))
          }),
          'the probe of the old port of web'
        )
        t.is(refused && refused.code, 'ECONNREFUSED', 'the old port of web refuses new connections')
        t.is(await echoed(socket, 'after'), 'after', 'the open stream to web still carries bytes')
      } finally {
        servers.restore()
        if (socket) socket.destroy()
        await listeners.close()
        servers.closeAll()
        conn.destroy()
      }
    })
  } finally {
    await echo.close()
    await web.close()
  }
}))
