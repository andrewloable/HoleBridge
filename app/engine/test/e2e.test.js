// The M2 engine scenario suite (HoleBridge-9be.1): the "Done when: Engine tests" items of docs/roadmap.md (M2), run on a
// hyperdht testnet against the engine (lib/engine.js) through its IPC frames, with the fake host (test/helpers/fake-host.js)
// as the host. One test per scenario. The stream that survives a dropped session is not here: the fake host cannot resume
// (HoleBridge-9be.3).
//
// Four seams keep the suite in virtual time and off the network:
// - the fake clock (createEngine's clock) runs the UDP flow's 60 s idle rule and the handoff code's 5 minutes;
// - socketFactory wraps the LAN search's sockets so a probe goes out only to 127.0.0.1: a search that does not find the
//   host sweeps the local /24s, and this suite sends nothing to the LAN;
// - dnsSocketFactory sends the VPN DNS's upstream queries to a resolver on 127.0.0.1, since port 53 needs root;
// - localAddresses gives the handoff listener loopback: no network interface is needed, and nothing reaches the LAN.
//
// The helpers are copied from engine.test.js, one copy per test file (test/helpers holds only the fake host and the vectors).
// Nothing here logs a key, a secret or a payload byte.
const test = require('brittle')
const b4a = require('b4a')
const createTestnet = require('hyperdht/testnet')
const TCP = require('bare-tcp')
const UDX = require('udx-native')
const sodium = require('sodium-universal')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const ipc = require('../lib/ipc.js')
const keys = require('../lib/keys.js')
const { createEngine } = require('../lib/engine.js')

// SETTLE bounds a wait for a message or a socket. REQUEST_SETTLE bounds a request, which derives keys (Argon2id) and may dial.
const SETTLE = 15000
const REQUEST_SETTLE = 30000
// FLOW_IDLE is the UDP flow's idle rule (lib/udp.js idleMs, 60 s). HANDOFF_LIFETIME is the handoff code's life
// (lib/handoff.js LINK_LIFETIME, 5 minutes).
const FLOW_IDLE = 60 * 1000
const HANDOFF_LIFETIME = 5 * 60 * 1000
// PAYLOAD is the size of each stream's payload in the concurrency scenario. BULK is the slow reader's stream.
const PAYLOAD = 48 * 1024
const BULK = 8 * 1024 * 1024
// The maximum payload of a UDP service datagram (lib/udp.js maxDatagram), and one byte over it.
const MAX_DATAGRAM = 1144

// The application key and the key of the first key-derivation vector. WRONG_KEY is the key of the vector's second
// key-derivation entry: a valid key of a host this suite does not run.
const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'
const WRONG_KEY = b4a.toString(hex(vectors.keys[2].normalized), 'utf8')

// SOCKS5 values (RFC 1928): the commands and the reply codes the tests check.
const CMD_UDP_ASSOCIATE = 0x03
const REP_SUCCEEDED = 0x00

// The address a DNS answer in the suite carries, from TEST-NET-3 (RFC 5737): the resolver's and the DNS target's answer.
const UPSTREAM_ANSWER = '203.0.113.9'
const TARGET_ANSWER = '192.0.2.7'

const udx = new UDX()

function noop() {}

function delay(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

// deferred() is a promise with its resolve function.
function deferred() {
  let resolve
  const promise = new Promise((r) => {
    resolve = r
  })
  return { promise, resolve }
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

// catchThrows runs a test body so that a throw fails only that test.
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

// fakeClock() -> { timers, advance(ms) }. Timers fire in virtual time order. advance(ms) fires every timer due within ms and
// lets the promise chains settle after each one, so a timer that a resolved promise schedules is in place before the next
// one fires.
function fakeClock() {
  let now = 0
  let lastId = 0
  const pending = new Map() // id -> { at, ms, fn }
  const timers = {
    setTimeout(fn, ms) {
      const id = ++lastId
      pending.set(id, { at: now + ms, fn })
      return id
    },
    clearTimeout(id) {
      pending.delete(id)
    }
  }
  const drain = async () => {
    for (let i = 0; i < 1000; i++) await null
  }
  async function advance(ms) {
    const end = now + ms
    await drain()
    for (let fired = 0; ; fired++) {
      if (fired > 100000) throw new Error('fake clock: too many timers fired in one advance')
      let next = null
      for (const [id, timer] of pending) {
        if (timer.at <= end && (next === null || timer.at < pending.get(next).at)) next = id
      }
      if (next === null) break
      const { at, fn } = pending.get(next)
      pending.delete(next)
      now = at
      fn()
      await drain()
    }
    now = end
  }
  return { timers, advance }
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
    read: (n, what = 'bytes', ms = SETTLE) => within(new Promise((resolve) => {
      want = { n, resolve }
      settle()
    }), what, ms)
  }
}

// echoTcp sends text to a local port and resolves with the bytes that come back, within ms.
async function echoTcp(port, text, ms = SETTLE) {
  const socket = await within(connectTcp(port), 'the local connection', ms)
  try {
    const reader = byteReader(socket)
    socket.write(b4a.from(text))
    return b4a.toString(await reader.read(b4a.byteLength(text), 'the echo', ms))
  } finally {
    socket.destroy()
  }
}

// listenLoopback starts a TCP server on 127.0.0.1 and resolves with its port.
async function listenLoopback(server) {
  await new Promise((resolve, reject) => {
    server.once('error', reject)
    server.listen(0, '127.0.0.1', 511, {}, resolve)
  })
  return server.address().port
}

// createTagServer answers each connection with tag first and then echoes what it reads, so a stream that reaches the wrong
// service shows in its first bytes.
async function createTagServer(tag) {
  const sockets = new Set()
  const server = TCP.createServer((socket) => {
    sockets.add(socket)
    socket.on('error', noop)
    socket.once('close', () => sockets.delete(socket))
    socket.write(b4a.from(tag))
    socket.on('data', (chunk) => socket.write(chunk))
    socket.on('end', () => socket.end())
  })
  const port = await listenLoopback(server)
  return {
    port,
    close: () =>
      new Promise((resolve) => {
        for (const socket of sockets) socket.destroy()
        server.close(resolve)
      })
  }
}

// createBulkServer sends total bytes on each connection, byte i being i % 251, and then keeps the connection open.
async function createBulkServer(total) {
  const pattern = b4a.alloc(total)
  for (let i = 0; i < total; i++) pattern[i] = i % 251
  const sockets = new Set()
  const server = TCP.createServer((socket) => {
    sockets.add(socket)
    socket.on('error', noop)
    socket.once('close', () => sockets.delete(socket))
    socket.write(pattern)
  })
  const port = await listenLoopback(server)
  return {
    port,
    close: () =>
      new Promise((resolve) => {
        for (const socket of sockets) socket.destroy()
        server.close(resolve)
      })
  }
}

// createUdpTarget starts a UDP server on 127.0.0.1. respond(payload) gives the reply to a datagram, or null for none. received
// holds every payload it got, in order.
function createUdpTarget(respond) {
  const socket = udx.createSocket()
  const received = []
  socket.on('error', noop)
  socket.on('message', (msg, from) => {
    const payload = b4a.from(msg)
    received.push(payload)
    const reply = respond(payload)
    if (reply) socket.trySend(reply, from.port, from.host)
  })
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    received,
    close: () => quiet(() => socket.close())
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

// loopbackOnly wraps a LAN search socket so that a probe goes out only to 127.0.0.1. The search's sweep sends to the local
// /24s, and every probe of this suite stays on loopback.
function loopbackOnly(socket) {
  const trySend = socket.trySend.bind(socket)
  socket.trySend = (payload, port, address) => (address === '127.0.0.1' ? trySend(payload, port, address) : undefined)
  return socket
}
const loopbackSockets = () => loopbackOnly(udx.createSocket())

// redirectPort53 wraps a socket so that a send to port 53 goes to port instead. VpnDns sends its upstream queries to port 53
// (lib/vpn-dns.js UPSTREAM_PORT), and only root can bind it.
function redirectPort53(socket, port) {
  const send = socket.send.bind(socket)
  socket.send = (payload, toPort, host) => send(payload, toPort === 53 ? port : toPort, host)
  return socket
}

// socksClient connects to the VPN front and asks for the no-authentication method (RFC 1928, section 3).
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

// queryName reads the name of the first question of a query.
function queryName(buf) {
  const labels = []
  let pos = 12
  while (buf[pos] !== 0) {
    labels.push(b4a.toString(buf.subarray(pos + 1, pos + 1 + buf[pos])))
    pos += buf[pos] + 1
  }
  return labels.join('.')
}

// dnsHeader reads the id, the rcode and the answer count of a DNS reply (RFC 1035, section 4.1.1).
function dnsHeader(reply) {
  return { id: (reply[0] << 8) | reply[1], response: (reply[2] & 0x80) !== 0, rcode: reply[3] & 0x0f, answers: (reply[6] << 8) | reply[7] }
}

// dnsAnswer is the reply to query with one A record for address (TTL 60): the query's id and question, QR and RA set.
function dnsAnswer(query, address) {
  const head = b4a.from(query.subarray(0, 12))
  head[2] |= 0x80
  head[3] |= 0x80
  head[6] = 0
  head[7] = 1
  const record = b4a.from([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, ...ipv4(address)])
  return b4a.concat([head, query.subarray(12), record])
}

// startRig creates an engine whose frames are decoded into out. request sends a request with the next id and resolves with
// the body of its reply. event resolves with the body of the first event of that name that match accepts, whether it came
// before or after the call. latest is the body of the last event of that name. options are passed to createEngine.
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
    raw,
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
    latest(name) {
      for (let i = out.length - 1; i >= 0; i--) {
        if (out[i].id === 0 && out[i].name === name) return out[i].body
      }
      return undefined
    },
    messages: out,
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

// captureErrors collects every line the engine logs (lib/log.js writes each one with console.error) until restore().
function captureErrors() {
  const original = console.error
  const lines = []
  console.error = (...args) => lines.push(args.map(String).join(' '))
  return { lines, restore: () => { console.error = original } }
}

// logged returns the parsed log entries that carry code, in order. A line that is not JSON is left out.
function logged(lines, code) {
  const entries = []
  for (const line of lines) {
    try {
      const entry = JSON.parse(line)
      if (entry.code === code) entries.push(entry)
    } catch {
      // not a log entry
    }
  }
  return entries
}

// connectBody is the connect request for the test host. The app knows no LAN address for it, so the search goes to the DHT
// and the route is direct.
function connectBody(ports = []) {
  return { host: 'home', key: TEST_KEY, appKey, lan: { addresses: [], port: 0, discoveryPort: 0 }, ports, bind: '127.0.0.1', identity: '', pin: '' }
}

// lanConnectBody is connectBody with a lan block: the host's LAN address, its LAN TCP port and its discovery port.
function lanConnectBody(lanPort, discoveryPort) {
  return { ...connectBody(), lan: { addresses: ['127.0.0.1'], port: lanPort, discoveryPort } }
}

// portOf is the local port the connect reply bound for a service.
function portOf(reply, service) {
  const entry = reply.ports.find((p) => p.service === service)
  return entry ? entry.port : 0
}

// lanKeyOf is the LAN probe key of a typed key: the key the probes are MACed with.
async function lanKeyOf(key) {
  return (await keys.derive(key, appKey)).lan
}

// encodeReply(lanKey, nonce, port) is the 64-byte reply the Go responder sends (internal/lan/probe.go EncodeReply; the bytes
// are in docs/architecture.md, Probe and reply bytes): magic HBLANR1, version 1, the probe's nonce, the LAN TCP port as a
// uint16 at bytes 24 and 25, zeros, and the MAC over bytes 0 to 31.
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

// probeIsSigned checks a probe the way the host's responder does, without lib/lan-probe.js: the magic HBLANQ1, version 1, and
// bytes 32 to 63 are the keyed BLAKE2b MAC of bytes 0 to 31 under lanKey (docs/architecture.md, Probe and reply bytes).
function probeIsSigned(lanKey, msg) {
  if (msg.length !== 256 || !b4a.equals(msg.subarray(0, 7), b4a.from('HBLANQ1')) || msg[7] !== 1) return false
  const expected = b4a.alloc(32)
  sodium.crypto_generichash(expected, msg.subarray(0, 32), lanKey)
  return b4a.equals(expected, msg.subarray(32, 64))
}

// startLanResponder is a LAN responder on 127.0.0.1. It answers a probe whose MAC is right under lanKey (probeIsSigned), with
// a reply that gives tcpPort and is MACed under replyKey (lanKey when not given). seen counts the probes it got and the replies
// it sent.
function startLanResponder(lanKey, tcpPort, replyKey = lanKey) {
  const socket = udx.createSocket()
  const seen = { probes: 0, answered: 0 }
  socket.on('error', noop)
  socket.on('message', (msg, from) => {
    seen.probes++
    if (!probeIsSigned(lanKey, msg)) return
    const nonce = msg.subarray(8, 24)
    seen.answered++
    socket.trySend(encodeReply(replyKey, nonce, tcpPort), from.port, from.host)
  })
  socket.bind(0, '127.0.0.1')
  return {
    port: socket.address().port,
    seen,
    close: () => quiet(() => socket.close())
  }
}

// dnsThrough sends one DNS query for name to a local UDP port and resolves with the reply.
async function dnsThrough(port, name) {
  const client = udpClient()
  try {
    client.send(dnsQuery(name), port)
    return (await client.next()).msg
  } finally {
    await client.close()
  }
}

// withSecret is the handoff link with its one-time secret replaced (lib/handoff.js: https://<host>/h#1.<key>.<secret>.<port>.<addresses>).
function withSecret(link, secret) {
  return link.replace(/#1\.([0-9a-f]{64})\.([0-9a-f]{32})\./, (match, publicKey) => `#1.${publicKey}.${secret}.`)
}

// randomHex(n) is n random bytes as lowercase hex.
function randomHex(n) {
  const buf = b4a.alloc(n)
  sodium.randombytes_buf(buf)
  return b4a.toString(buf, 'hex')
}

test('one host with three services serves concurrent streams, each on its own service', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const names = ['alpha', 'beta', 'gamma']
    const perService = 3
    const tags = []
    for (const name of names) tags.push(await createTagServer(`${name}:`))
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: names.map((name, i) => ({ name, kind: 'tcp', target: { port: tags[i].port } }))
    })
    const rig = startRig(testnet)
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      t.is(new Set(names.map((name) => portOf(reply, name))).size, names.length, 'each service is bound to a port of its own')

      // Every stream opens its connection, reads its service's tag, and waits until all nine are open before it writes.
      const everyOpen = deferred()
      const release = deferred()
      let open = 0
      const streamJob = async (name, port, fill) => {
        const socket = await within(connectTcp(port), `the connection to ${name}`)
        try {
          const reader = byteReader(socket)
          const tag = await reader.read(b4a.byteLength(`${name}:`), `the tag of ${name}`)
          if (++open === names.length * perService) everyOpen.resolve()
          await within(release.promise, 'every stream open')
          const payload = b4a.alloc(PAYLOAD, fill)
          socket.write(payload)
          const echoed = await reader.read(PAYLOAD, `the echo on ${name}`)
          return { tag: b4a.toString(tag), same: b4a.equals(echoed, payload) }
        } finally {
          socket.destroy()
        }
      }
      const jobs = []
      names.forEach((name, i) => {
        for (let k = 0; k < perService; k++) {
          const job = streamJob(name, portOf(reply, name), i * perService + k + 1)
          job.catch(noop) // a job that fails while the test waits on another step is handled here; Promise.all reports it
          jobs.push(job)
        }
      })
      await within(everyOpen.promise, 'all nine streams open at once')
      t.ok((await rig.request('status', { host: 'home' })).ok, 'the status request is ok')
      t.is(rig.latest('status').streams, names.length * perService, 'the host reports nine streams open at the same time')
      release.resolve()
      const results = await within(Promise.all(jobs), 'the nine streams')
      const wantTags = names.flatMap((name) => Array(perService).fill(`${name}:`))
      t.alike(results.map((r) => r.tag), wantTags, 'each stream starts with the tag of its own service')
      t.ok(results.every((r) => r.same), 'and each one returns its own payload byte-exact')
    } finally {
      await quiet(() => rig.close())
      await quiet(() => host.close())
      for (const tag of tags) await quiet(() => tag.close())
    }
  })
}))

test('a slow reader on one stream does not stall the other streams, and its bytes arrive intact once it reads', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const bulk = await createBulkServer(BULK)
    const echo = await createEchoServer()
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [
        { name: 'bulk', kind: 'tcp', target: { port: bulk.port } },
        { name: 'web', kind: 'tcp', target: { port: echo.port } }
      ]
    })
    const rig = startRig(testnet)
    let slow = null
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')

      // The slow reader takes the bulk stream and stops reading it.
      slow = await within(connectTcp(portOf(reply, 'bulk')), 'the bulk connection')
      let offset = 0
      let bad = 0
      slow.on('data', (chunk) => {
        for (let i = 0; i < chunk.length; i++) if (chunk[i] !== (offset + i) % 251) bad++
        offset += chunk.length
      })
      slow.pause()
      await delay(1000)
      t.ok(offset < BULK, 'the slow reader holds the bulk stream: it has taken less than the whole of it')

      const echoed = await echoTcp(portOf(reply, 'web'), 'not stalled', 5000)
      t.is(echoed, 'not stalled', 'a second stream on the same host echoes within 5 s while the bulk stream is stalled')

      slow.resume()
      await poll(() => offset === BULK, 'the rest of the bulk stream', REQUEST_SETTLE)
      t.is(bad, 0, 'once it reads, the bulk stream arrives byte-exact')
      t.is(offset, BULK, 'all 8 MiB arrive')
    } finally {
      if (slow !== null) slow.destroy()
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => echo.close())
      await quiet(() => bulk.close())
    }
  })
}))

test('a wrong key is turned away: no route, no service, and HB-LOOKUP-TIMEOUT from the search', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [{ name: 'web', kind: 'tcp', target: { port: echo.port } }]
    })
    const rig = startRig(testnet)
    try {
      // No host answers for the wrong key's public key, so the search fails on the testnet at once (measured: the reply comes
      // in about 0.1 s, with HyperDHT's PEER_NOT_FOUND) and the engine replies HB-LOOKUP-TIMEOUT. The 60 s limit is not reached.
      const reply = await rig.request('connect', { ...connectBody(), host: 'wrong', key: WRONG_KEY })
      t.is(reply.ok, false, 'the wrong-key connect is not ok')
      t.is(reply.code, 'HB-LOOKUP-TIMEOUT', 'it gives up with HB-LOOKUP-TIMEOUT')
      t.alike(reply.ports, [], 'and binds no port')
      t.alike(reply.services, [], 'and learns no service')
      const admitted = rig.messages.filter((m) => m.id === 0 && m.body && m.body.host === 'wrong' && (
        m.name === 'services' || (m.name === 'session' && m.body.up) || (m.name === 'route' && ['lan', 'direct', 'relay'].includes(m.body.route))
      ))
      t.alike(admitted.map((m) => m.name), [], 'the host never comes up: no session, route or services event for it')

      // The same engine reaches the host with the right key, so the refusal is the key's and not the network's.
      const good = await rig.request('connect', { ...connectBody(), host: 'home' })
      t.ok(good.ok, 'the right key on the same engine connects')
      t.is(good.route, 'direct', 'over the direct route')
      t.alike(good.services.map((s) => s.name), ['web'], 'and lists the host service')
    } finally {
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => echo.close())
    }
  })
}))

test('an open of a service the host no longer shares is rejected with HB-UNKNOWN-SERVICE and the fixed reason', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [
        { name: 'web', kind: 'tcp', target: { port: echo.port } },
        { name: 'retired', kind: 'tcp', target: { port: echo.port }, unshared: true }
      ]
    })
    const rig = startRig(testnet)
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      t.ok(portOf(reply, 'retired') > 0, 'the handshake lists the retired service, so the app binds a port for it')

      const local = await within(connectTcp(portOf(reply, 'retired')), 'the local connection to the retired service')
      const closed = new Promise((resolve) => {
        local.once('end', resolve)
        local.once('close', resolve)
      })
      const refusal = await rig.event('reject', (b) => b.service === 'retired')
      t.is(refusal.host, 'home', 'the reject event names the host')
      t.is(refusal.code, 'HB-UNKNOWN-SERVICE', 'the host refuses the open with code 1, as HB-UNKNOWN-SERVICE')
      t.is(refusal.reason, 'unknown service', 'the reason is the fixed text for the code, not the host text')
      await within(closed, 'the local connection is closed')
      local.destroy()

      t.is(await echoTcp(portOf(reply, 'web'), 'still up'), 'still up', 'the session still serves the other services')
    } finally {
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => echo.close())
    }
  })
}))

test('a LAN probe is answered only when it is signed, and a LAN answer is used only when it is signed under the host key', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [{ name: 'web', kind: 'tcp', target: { port: echo.port } }],
      lan: true
    })
    const lanKey = await lanKeyOf(TEST_KEY)
    const otherKey = await lanKeyOf(WRONG_KEY)
    try {
      // A probe signed under the host's key, answered with a reply signed under it: the LAN route.
      const signed = startLanResponder(lanKey, host.lanPort)
      const rigSigned = startRig(testnet, { socketFactory: loopbackSockets })
      try {
        const reply = await rigSigned.request('connect', lanConnectBody(host.lanPort, signed.port))
        t.is(reply.route, 'lan', 'a signed probe is answered and the route is lan')
        t.ok(signed.seen.answered > 0, 'the responder answered probes signed under the host key')
        t.is(await echoTcp(portOf(reply, 'web'), 'over the lan'), 'over the lan', 'the service answers over the LAN route')
      } finally {
        await rigSigned.close()
        await signed.close()
      }

      // The engine's probes are signed under the host's key, so a responder that checks them under another key answers none.
      const strict = startLanResponder(otherKey, host.lanPort)
      const rigStrict = startRig(testnet, { socketFactory: loopbackSockets })
      try {
        const reply = await rigStrict.request('connect', lanConnectBody(host.lanPort, strict.port))
        t.ok(strict.seen.probes > 0, 'the engine sent probes to the responder')
        t.is(strict.seen.answered, 0, 'the responder answered none of them: they are not signed under its key')
        t.is(reply.route, 'direct', 'the route falls back to the direct route')
      } finally {
        await rigStrict.close()
        await strict.close()
      }

      // A responder that answers signed probes with a reply signed under another key: the engine takes no LAN answer from it.
      const forging = startLanResponder(lanKey, host.lanPort, otherKey)
      const rigForging = startRig(testnet, { socketFactory: loopbackSockets })
      try {
        const reply = await rigForging.request('connect', lanConnectBody(host.lanPort, forging.port))
        t.ok(forging.seen.answered > 0, 'the responder did send replies')
        t.is(reply.route, 'direct', 'the engine ignores a reply that is not signed under the host key, and the route is direct')
      } finally {
        await rigForging.close()
        await forging.close()
      }
    } finally {
      await quiet(() => host.close())
      await quiet(() => echo.close())
    }
  })
}))

test('a DNS query through a udp service reaches the host and its answer returns, on the LAN route and on the direct route', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const target = createUdpTarget((query) => dnsAnswer(query, TARGET_ANSWER))
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [{ name: 'dns', kind: 'udp', target: { port: target.port } }],
      lan: true
    })
    const lanKey = await lanKeyOf(TEST_KEY)
    const rigDirect = startRig(testnet)
    const responder = startLanResponder(lanKey, host.lanPort)
    const rigLan = startRig(testnet, { socketFactory: loopbackSockets })
    try {
      const direct = await rigDirect.request('connect', connectBody())
      t.is(direct.route, 'direct', 'the direct connect is on the direct route')
      const viaDirect = await dnsThrough(portOf(direct, 'dns'), 'web.example')
      t.is(dnsHeader(viaDirect).id, 0x1234, 'on the direct route the reply carries the query id')
      t.ok(dnsHeader(viaDirect).response && dnsHeader(viaDirect).rcode === 0, 'and is a successful response')
      t.is([...viaDirect.subarray(viaDirect.length - 4)].join('.'), TARGET_ANSWER, 'with the answer the host target gave')

      const lan = await rigLan.request('connect', lanConnectBody(host.lanPort, responder.port))
      t.is(lan.route, 'lan', 'the LAN connect is on the lan route')
      const viaLan = await dnsThrough(portOf(lan, 'dns'), 'web.example')
      t.is(dnsHeader(viaLan).id, 0x1234, 'on the LAN route the reply carries the query id')
      t.ok(dnsHeader(viaLan).response && dnsHeader(viaLan).rcode === 0, 'and is a successful response')
      t.is([...viaLan.subarray(viaLan.length - 4)].join('.'), TARGET_ANSWER, 'with the answer the host target gave, over the LAN')
      t.is(target.received.length, 2, 'the host target got one query per route')
    } finally {
      await quiet(() => rigDirect.close())
      await quiet(() => rigLan.close())
      await quiet(() => responder.close())
      await quiet(() => host.close())
      await quiet(() => target.close())
    }
  })
}))

test('an oversized datagram is dropped before the service, and HB-UDP-TOO-LARGE is logged once per flow', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const target = createUdpTarget((payload) => payload)
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [{ name: 'game', kind: 'udp', target: { port: target.port } }]
    })
    const rig = startRig(testnet)
    const errors = captureErrors()
    const first = udpClient()
    const second = udpClient()
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      const game = portOf(reply, 'game')
      const oversized = b4a.alloc(MAX_DATAGRAM + 1, 0x78)

      first.send(b4a.from('hello'), game)
      t.is(b4a.toString((await first.next()).msg), 'hello', 'a normal datagram opens a flow and comes back')
      first.send(oversized, game)
      first.send(oversized, game)
      first.send(b4a.from('again'), game)
      t.is(b4a.toString((await first.next()).msg), 'again', 'the flow still carries a normal datagram after the oversized ones')
      t.is(logged(errors.lines, 'HB-UDP-TOO-LARGE').length, 1, 'two oversized datagrams on one flow log HB-UDP-TOO-LARGE once')

      second.send(oversized, game)
      second.send(b4a.from('other'), game)
      t.is(b4a.toString((await second.next()).msg), 'other', 'a second source gets its own flow, which carries a normal datagram')
      const lines = logged(errors.lines, 'HB-UDP-TOO-LARGE')
      t.is(lines.length, 2, 'the second flow logs HB-UDP-TOO-LARGE once of its own')
      t.is(new Set(lines.map((e) => e.flow)).size, 2, 'and the two lines name two different flows')
      t.alike(target.received.map((p) => p.length), [5, 5, 5], 'the service received the three normal datagrams and no oversized one')
      t.ok(!errors.lines.some((line) => line.includes('xxxxxxxx')), 'no log line carries payload bytes')
    } finally {
      errors.restore()
      first.close()
      second.close()
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => target.close())
    }
  })
}))

test('a UDP flow closes 60 s after its last datagram, on the fake clock, and each datagram restarts the 60 s', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const target = createUdpTarget((payload) => payload)
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [{ name: 'game', kind: 'udp', target: { port: target.port } }]
    })
    const clock = fakeClock()
    const rig = startRig(testnet, { clock: clock.timers })
    const client = udpClient()
    const flows = async () => {
      await rig.request('status', { host: 'home' })
      return rig.latest('status').flows
    }
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      const game = portOf(reply, 'game')

      client.send(b4a.from('one'), game)
      t.is(b4a.toString((await client.next()).msg), 'one', 'the first datagram opens a flow and comes back')
      t.is(await flows(), 1, 'one flow is open')

      await clock.advance(30_000)
      client.send(b4a.from('two'), game)
      t.is(b4a.toString((await client.next()).msg), 'two', 'a datagram at 30 s comes back on the same flow')
      await clock.advance(FLOW_IDLE / 2) // 60 s: the first datagram is 60 s old, the one at 30 s is 30 s old
      t.is(await flows(), 1, 'the flow is still open at 60 s, since the datagram at 30 s restarted its 60 s')
      await clock.advance(FLOW_IDLE / 2 - 1)
      t.is(await flows(), 1, 'and still open just before 90 s')
      await clock.advance(1)
      t.is(await flows(), 0, 'and closed at 90 s, 60 s after its last datagram')

      client.send(b4a.from('three'), game)
      t.is(b4a.toString((await client.next()).msg), 'three', 'the next datagram opens a new flow')
      t.is(await flows(), 1, 'which is open')
    } finally {
      client.close()
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => target.close())
    }
  })
}))

test('a handoff box is accepted only with the right secret, and refused once the code has expired', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const clock = fakeClock()
    const tv = startRig(testnet, { clock: clock.timers, localAddresses: () => ['127.0.0.1'] })
    const phone = startRig(testnet)
    try {
      t.ok((await tv.request('handoff.listen', {})).ok, 'handoff.listen replies ok')
      const code = await tv.event('handoff.code')
      t.ok(/^https:\/\//.test(code.link), 'the code is an https link')

      // A box sealed with another secret is refused, and the TV keeps listening.
      const wrongSecret = randomHex(16)
      const refused = await phone.request('handoff.send', { link: withSecret(code.link, wrongSecret), name: 'home', key: TEST_KEY, appKey })
      t.is(refused.code, 'HB-HANDOFF-REFUSED', 'a box with the wrong secret is refused')
      t.ok(!tv.messages.some((m) => m.name === 'handoff.received'), 'the TV adds no host for it')

      const sent = await phone.request('handoff.send', { link: code.link, name: 'home', key: TEST_KEY, appKey })
      t.ok(sent.ok, 'the box with the right secret is accepted after the refusal')
      const received = await tv.event('handoff.received')
      t.is(received.name, 'home', 'the TV receives the host name')
      t.is(keys.normalize(received.key), keys.normalize(TEST_KEY), 'and its key')
      t.ok(b4a.equals(received.appKey, appKey), 'and its application key')

      // A new code lives 5 minutes on the fake clock: still valid at 4 minutes 59.999 s, expired at 5 minutes.
      await tv.request('handoff.listen', {})
      const late = await tv.event('handoff.code', (b) => b.link !== code.link)
      await clock.advance(HANDOFF_LIFETIME - 1)
      t.ok(!tv.messages.some((m) => m.name === 'error' && m.body.code === 'HB-HANDOFF-EXPIRED'), 'the code is still valid just before 5 minutes')
      await clock.advance(1)
      const expired = await tv.event('error', (b) => b.code === 'HB-HANDOFF-EXPIRED')
      t.is(expired.code, 'HB-HANDOFF-EXPIRED', 'the code expires at 5 minutes')
      const after = await phone.request('handoff.send', { link: late.link, name: 'home', key: TEST_KEY, appKey })
      t.is(after.code, 'HB-HANDOFF-UNREACHABLE', 'a box sent after the expiry finds no listener, and is refused')
    } finally {
      await quiet(() => tv.close())
      await quiet(() => phone.close())
    }
  })
}))

test('in VPN mode, a name resolves only for a configured service, and every other DNS query is forwarded', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const echo = await createEchoServer()
    const host = await createFakeHost({
      testnet,
      key: TEST_KEY,
      appKey,
      services: [
        { name: 'web', kind: 'tcp', target: { port: echo.port } },
        { name: 'game', kind: 'udp', target: { port: echo.port } }
      ]
    })
    // The resolver answers every query it gets with UPSTREAM_ANSWER, so a reply with that address came from it.
    const resolver = createUdpTarget((query) => dnsAnswer(query, UPSTREAM_ANSWER))
    const rig = startRig(testnet, { dnsSocketFactory: () => redirectPort53(udx.createSocket(), resolver.port) })
    let client = null
    const udp = udpClient()
    try {
      const reply = await rig.request('connect', connectBody())
      t.ok(reply.ok, 'the connect reply is ok')
      const start = await rig.request('vpn.start', {
        services: [{ host: 'home', service: 'web', address: '198.18.0.2', port: portOf(reply, 'web') }],
        dnsUpstream: ['127.0.0.1']
      })
      t.ok(start.ok, 'vpn.start replies ok')
      const vpn = await rig.event('vpn')
      client = await socksClient(vpn.port)
      const relay = await socksRequest(client, CMD_UDP_ASSOCIATE, '0.0.0.0', 0)
      t.is(relay.rep, REP_SUCCEEDED, 'UDP ASSOCIATE succeeds')

      // The DNS server is 198.18.0.1, port 53, behind the association (spec/ipc.md, point 7).
      const ask = async (name) => {
        udp.send(socksDatagram('198.18.0.1', 53, dnsQuery(name)), relay.bound.port)
        const answer = (await udp.next()).msg.subarray(10)
        return { header: dnsHeader(answer), address: answer.length >= 4 ? [...answer.subarray(answer.length - 4)].join('.') : '' }
      }

      const local = await ask('web.home.internal')
      t.is(local.header.rcode, 0, 'a configured service name is answered')
      t.is(local.address, '198.18.0.2', 'with its VPN address')
      t.alike(resolver.received.map(queryName), [], 'and that query is not forwarded')

      const game = await ask('game.home.internal')
      t.is(game.address, UPSTREAM_ANSWER, 'a name of a service the host shares but the VPN does not configure is not resolved locally')
      const outside = await ask('example.com')
      t.is(outside.address, UPSTREAM_ANSWER, 'a name that is no service is forwarded, and answered by the upstream')
      t.alike(resolver.received.map(queryName), ['game.home.internal', 'example.com'], 'the upstream got exactly the two forwarded queries, in order')
    } finally {
      if (client !== null) client.socket.destroy()
      udp.close()
      await quiet(() => rig.close())
      await quiet(() => host.close())
      await quiet(() => echo.close())
      await quiet(() => resolver.close())
    }
  })
}))
