// The app engine for the Go interop tests (interop/harness_test.go). The test runs it as a child process under bare, from
// this directory, and drives it over stdio, so the tests exercise the engine the app runs against the real Go host.
//
//   bare engine-peer.js --bootstrap HOST:PORT[,HOST:PORT...]
//
// The engine is built by app/engine/lib/engine.js, the module app/engine/index.js builds its IPC on. Every request is
// encoded and every reply and event decoded by app/engine/lib/ipc.js, so the frames are the ones the app sends and reads.
// This file implements no engine request. Its Holepunch modules (b4a, bare-pipe, bare-tcp, udx-native) are loaded from
// app/engine/node_modules, the copies the engine itself uses, so nothing is installed here.
//
// Stdio: one JSON object per line. The first line is {"ready":true,"role":"engine"}. Each command on stdin carries an
// "id" that its reply repeats:
//   {"id":N,"cmd":"connect","host":"<name>","key":"<9 symbols>","appKey":"<64 hex>","bind":"127.0.0.1","ports":[]}
//       -> {"id":N,"ok":true,"code":"","detail":"","route":"lan"|"direct"|"relay","services":[...],"ports":[{"service":S,"port":P}]}
//          or {"id":N,"ok":false,"code":"HB-...","detail":"..."}
//          An optional "lan":{"addresses":[...],"port":P,"discoveryPort":D} is the host's LAN block as the app keeps it;
//          without it the block is empty and the search is DHT only (interop/lan_test.go passes one). An optional
//          "identity" and "pin" are what the app has saved for the host (interop/access_test.go).
//   {"id":N,"cmd":"open","port":P}                   -> a TCP connection to 127.0.0.1:P: {"id":N,"ok":true,"conn":C}
//   {"id":N,"cmd":"send","conn":C,"data":"<base64>"}   -> writes the bytes, then reads back as many: {"id":N,"ok":true,"data":"<base64>"}
//   {"id":N,"cmd":"udp","port":P,"data":"<base64>"}    -> one datagram to 127.0.0.1:P, then the first datagram back: {"id":N,"ok":true,"data":"<base64>"}
//       An optional "waitMs":W sets how long the reply is waited for (default 30000); no reply in time is
//       {"id":N,"ok":false,"code":"PEER","detail":"timed out waiting for the datagram back"} (interop/udp_test.go)
//   {"id":N,"cmd":"status","host":"<name>"}            -> the IPC status event, then the reply
//   {"id":N,"cmd":"close","host":"<name>"}             -> the IPC reply
//   {"id":N,"cmd":"close-conn","conn":C}               -> {"id":N,"ok":true}
//   {"id":N,"cmd":"pause-conn","conn":C} / "resume-conn" -> {"id":N,"ok":true}: stops or restarts the reads of the local
//       socket, so the engine's stream behind it backs up (test only; interop/direct_test.go)
//   {"id":N,"cmd":"write","conn":C,"data":"<base64>"}  -> writes the bytes and does not wait: {"id":N,"ok":true}
//   {"id":N,"cmd":"read","conn":C,"bytes":N}           -> waits for N bytes to come back: {"id":N,"ok":true,"data":"<base64>"}
//   {"id":N,"cmd":"vpn-start","services":[{"host","service","address","port"}]} -> the engine's vpn.start (test only;
//       interop/direct_test.go): {"id":N,"ok":true}, and the front's port comes in {"event":"vpn","port":P,"addresses":[...]}
//   Each handshake the engine decodes from the host is also reported before the connect reply, as
//   {"event":"handshake","raw":"<base64 of the handshake bytes>"} (test seam, interop/direct_test.go).
//   {"id":N,"cmd":"drop-transport"}                    -> {"id":N,"ok":true} (ends the DHT connections; streams stay open)
//   {"id":N,"cmd":"relay","key":"<9 symbols>","appKey":"<64 hex>","relayStandIn":true}
//       -> the engine's relay request: its DHT is made with the member pair of the key (test only; interop/relay_test.go).
//          relayStandIn sets up the stand-in for the relay test (standInForRelay): {"id":N,"ok":true}
//   {"id":N,"cmd":"fail-next-dial","code":"<HyperDHT error code>"} -> {"id":N,"ok":true}: the next dial this peer makes is
//          destroyed at once with an error carrying that code, as a failed hole punch is (test only; interop/relay_test.go)
//   {"id":N,"cmd":"find-host","key":"<9 symbols>","appKey":"<64 hex>","port":D,"lastKnown":["<ip>"],"localAddresses":["<ip>"]}
//       -> one LAN search of the host (lib/lan-probe.js findHost), with the LAN key derived from the key (lib/keys.js):
//          {"id":N,"ok":true,"found":true,"address":"<ip>","port":P} or {"id":N,"ok":true,"found":false}. The search probes
//          lastKnown and sweeps the /24s of localAddresses, and nothing else (test only; interop/lan_test.go).
//   {"id":N,"cmd":"loopback-lan"}                      -> {"id":N,"ok":true}: from here on the engine reports the loopback address as
//          its only local address, so a LAN search it runs sweeps 127.0.0.x and never the local network (test only; lan_test.go)
// A command the peer does not know, or one it cannot run, replies {"id":N,"ok":false,"code":"PEER","detail":"..."}.
// Every event the engine emits goes to stdout as {"event":"<name>", ...body} with no id, in the order it happens.
// Closing stdin ends the engine (engine.close()) and exits. Log lines go to stderr.
//
// Keys reach the engine only inside the connect command on stdin, as the app sends them inside IPC frames. They are
// never put on the command line. The harness passes the test values only.

'use strict'

// index.js sends console output to stderr, because on desktop stdout carries IPC frames. This peer's stdout carries
// JSON lines, so the same rule holds here.
console.log = console.error
console.info = console.error
console.debug = console.error

// Test seam for the resume test (interop/resume_test.go): the DHT connections this peer dials are recorded, so that
// drop-transport can end one's transport. The handshake flags are not touched here: the engine offers what lib/connect.js
// offers, so the resume test checks the shipped default.
const CONNECT_PATH = require.resolve('../../app/engine/lib/connect.js', __filename)
const HyperDHT = require(require.resolve('hyperdht', CONNECT_PATH))
const dialed = new Set()
// Test seam for the relay retry tests (interop/relay_test.go): fail-next-dial sets failNextDial to a HyperDHT error code,
// and the next dial is destroyed on the next tick with an error that carries it, as a failed hole punch is. A loopback
// testnet cannot make a punch fail, so the test stands in for one. The seam disarms itself after that dial.
let failNextDial = null
const realDhtConnect = HyperDHT.prototype.connect
HyperDHT.prototype.connect = function connectRecorded(...args) {
  const conn = realDhtConnect.apply(this, args)
  dialed.add(conn)
  conn.once('close', () => dialed.delete(conn))
  if (failNextDial !== null) {
    const code = failNextDial
    failNextDial = null
    setImmediate(() => conn.destroy(Object.assign(new Error(code), { code })))
  }
  return conn
}

// Test seam for the direct test (interop/direct_test.go): the raw bytes of each handshake the engine decodes from the host
// go out as a {"event":"handshake","raw":"<base64>"} line, so the test can read what the host sent. The decode itself is not
// changed: its bytes are only copied.
const protocolModule = require('../../app/engine/lib/protocol.js')
const realHandshakeDecode = protocolModule.handshake.decode
protocolModule.handshake.decode = function observedHandshakeDecode(state) {
  const start = state.start
  const m = realHandshakeDecode.call(this, state)
  write({ event: 'handshake', raw: b4a.toString(state.buffer.subarray(start, state.start), 'base64') })
  return m
}

const { createEngine } = require('../../app/engine/lib/engine.js')
const ipc = require('../../app/engine/lib/ipc.js')
const keys = require('../../app/engine/lib/keys.js')
const { findHost, createStop } = require('../../app/engine/lib/lan-probe.js')

// fromEngine loads a package the way app/engine does: from app/engine/node_modules, found from the engine's own
// module. require.resolve with a parent file is bare's resolution, the same one the engine's modules use.
const ENGINE_MODULE = require.resolve('../../app/engine/lib/engine.js', __filename)
const fromEngine = (name) => require(require.resolve(name, ENGINE_MODULE))
const b4a = fromEngine('b4a')
const Pipe = fromEngine('bare-pipe')
const TCP = fromEngine('bare-tcp')
const UDX = fromEngine('udx-native')

const LOOPBACK = '127.0.0.1'
const WAIT_MS = 30000 // how long a send or a datagram waits for its bytes back

function bootstrapFrom(argv) {
  const at = argv.indexOf('--bootstrap')
  if (at < 0 || argv[at + 1] === undefined) throw new Error('engine-peer needs --bootstrap HOST:PORT[,HOST:PORT...]')
  return argv[at + 1].split(',').map((node) => {
    const colon = node.lastIndexOf(':')
    const port = Number(node.slice(colon + 1))
    if (colon <= 0 || !Number.isInteger(port) || port <= 0 || port > 65535) {
      throw new Error(`bootstrap node must be host:port, got ${node}`)
    }
    return { host: node.slice(0, colon), port }
  })
}

const stdin = new Pipe(0)
const stdout = new Pipe(1)

function write(obj) {
  stdout.write(b4a.from(JSON.stringify(obj) + '\n'))
}

// waiting maps an IPC request id to the resolve of the call that sent it. Events have id 0 and are not in it.
const waiting = new Map()
let nextFrameId = 1

function onFrame(frame) {
  const msg = ipc.decode(frame)
  if (msg.id === 0) {
    write({ event: msg.name, ...msg.body })
    return
  }
  const resolve = waiting.get(msg.id)
  if (resolve !== undefined) {
    waiting.delete(msg.id)
    resolve(msg.body)
  }
}

const engine = createEngine({ send: onFrame, testnetBootstrap: bootstrapFrom(Bare.argv.slice(2)) })

// ask encodes one IPC request, sends it to the engine and resolves with the reply body. A request the engine raises
// on (rather than answers) resolves as a failed reply, so a command always gets its line back.
function ask(name, body) {
  const id = nextFrameId++
  return new Promise((resolve) => {
    waiting.set(id, resolve)
    let sent
    try {
      sent = engine.receive(ipc.encode({ name, id, body }))
    } catch (err) {
      sent = Promise.reject(err)
    }
    sent.catch(() => {
      if (waiting.delete(id)) resolve({ ok: false, code: 'PEER', detail: 'the engine raised on the request' })
    })
  })
}

// The TCP connections the open command makes, by the number the reply gives: the socket, the bytes received and not yet
// read by a send, and the state the socket reports.
const conns = new Map()
let nextConn = 1

function openConn(port) {
  return new Promise((resolve) => {
    const socket = new TCP.Socket()
    const conn = { socket, buffered: b4a.alloc(0), notify: null, error: null }
    let connected = false
    socket.on('data', (chunk) => {
      conn.buffered = b4a.concat([conn.buffered, chunk])
      if (conn.notify !== null) conn.notify()
    })
    socket.on('error', (err) => {
      conn.error = err.code || 'error'
      if (!connected) {
        resolve({ ok: false, code: 'PEER', detail: `connect: ${conn.error}` })
      } else if (conn.notify !== null) {
        conn.notify()
      }
    })
    socket.on('end', () => {
      conn.error = conn.error || 'closed by the peer'
      if (conn.notify !== null) conn.notify()
    })
    socket.connect(port, LOOPBACK, () => {
      connected = true
      const id = nextConn++
      conns.set(id, conn)
      resolve({ ok: true, conn: id })
    })
  })
}

// until resolves true once ready() holds, and false when the connection fails or the wait runs out first.
function until(conn, ready) {
  return new Promise((resolve) => {
    let timer = null
    const check = () => {
      if (ready()) {
        finish(true)
      } else if (conn.error !== null) {
        finish(false)
      }
    }
    const finish = (ok) => {
      clearTimeout(timer)
      conn.notify = null
      resolve(ok)
    }
    conn.notify = check
    timer = setTimeout(() => finish(false), WAIT_MS)
    check()
  })
}

async function sendBytes(id, data) {
  const conn = conns.get(id)
  if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
  const bytes = b4a.from(data, 'base64')
  conn.socket.write(bytes)
  const got = await until(conn, () => conn.buffered.byteLength >= bytes.byteLength)
  if (!got) return { ok: false, code: 'PEER', detail: conn.error || 'timed out waiting for the bytes back' }
  const back = conn.buffered.subarray(0, bytes.byteLength)
  conn.buffered = conn.buffered.subarray(bytes.byteLength)
  return { ok: true, data: b4a.toString(back, 'base64') }
}

// readBytes waits until n bytes have come back on the connection, and returns them. send writes first; read only waits.
async function readBytes(id, n) {
  const conn = conns.get(id)
  if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
  const got = await until(conn, () => conn.buffered.byteLength >= n)
  if (!got) return { ok: false, code: 'PEER', detail: conn.error || 'timed out waiting for the bytes back' }
  const back = conn.buffered.subarray(0, n)
  conn.buffered = conn.buffered.subarray(n)
  return { ok: true, data: b4a.toString(back, 'base64') }
}

// One UDX socket, bound on loopback, sends the datagrams and takes the replies, one at a time.
let udp = null
let udpWaiter = null

function udpSocket() {
  if (udp === null) {
    udp = new UDX().createSocket()
    udp.bind(0, LOOPBACK)
    udp.on('message', (msg) => {
      if (udpWaiter !== null) {
        const deliver = udpWaiter
        udpWaiter = null
        deliver(msg)
      }
    })
  }
  return udp
}

async function sendDatagram(port, data, waitMs = WAIT_MS) {
  const socket = udpSocket()
  let timer = null
  const reply = new Promise((resolve) => {
    udpWaiter = resolve
    timer = setTimeout(() => resolve(null), waitMs)
  })
  await socket.send(b4a.from(data, 'base64'), port, LOOPBACK)
  const msg = await reply
  clearTimeout(timer)
  udpWaiter = null
  if (msg === null) return { ok: false, code: 'PEER', detail: 'timed out waiting for the datagram back' }
  return { ok: true, data: b4a.toString(msg, 'base64') }
}

// Test seam for the relay test (interop/relay_test.go): the engine's DHT stands in for a client on a randomized NAT that
// the relay is the only way to reach. It changes this process's DHT only; nothing in the engine changes. On a first
// dial the engine offers the relay only when its own NAT randomizes (app/engine/lib/relay.js relayPolicy); connectDirect
// forces it once after a punch failure (lib/connect.js). A loopback testnet is never randomized,
// so `randomized` reads true here (dht-rpc's getter, on the prototype the engine's HyperDHT inherits). The accessor is
// set before the relay request makes the DHT.
let standIn = false
function standInForRelay() {
  if (standIn) return
  standIn = true
  const DHT = fromEngine('dht-rpc')
  Object.defineProperty(DHT.prototype, 'randomized', { get: () => true, configurable: true })
}

// The clock of the LAN search: the timers of lib/engine.js, which the engine uses when it is given none.
const clock = { setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: (id) => clearTimeout(id) }

// lanBlock is the lan block of a connect: the host's LAN block as the app keeps it, or an empty one (the DHT search only).
function lanBlock(lan) {
  if (lan === undefined) return { addresses: [], port: 0, discoveryPort: 0 }
  return { addresses: lan.addresses, port: lan.port, discoveryPort: lan.discoveryPort }
}

// findLan runs one LAN search of a host, as lib/engine.js lanSearch does, except for the addresses it probes and sweeps,
// which the test gives. The reply carries the host's address and LAN port only: no key and no LAN key.
async function findLan(cmd) {
  const { lan: lanKey } = await keys.derive(cmd.key, b4a.from(cmd.appKey, 'hex'))
  const found = await findHost({
    lanKey,
    lastKnown: cmd.lastKnown,
    localAddresses: cmd.localAddresses,
    port: cmd.port,
    socketFactory: () => new UDX().createSocket(),
    timers: clock,
    stop: createStop()
  })
  if (found === null) return { ok: true, found: false }
  return { ok: true, found: true, address: found.address, port: found.port }
}

const commands = {
  connect: (cmd) =>
    ask('connect', {
      host: cmd.host,
      key: cmd.key,
      appKey: b4a.from(cmd.appKey, 'hex'),
      lan: lanBlock(cmd.lan),
      ports: cmd.ports || [],
      bind: cmd.bind || LOOPBACK,
      identity: cmd.identity || '',
      pin: cmd.pin || ''
    }),
  'find-host': (cmd) => findLan(cmd),
  // loopback-lan makes the engine's local addresses the loopback address alone (udx-native's networkInterfaces, which
  // lib/engine.js reads for a LAN search's sweep and for the handoff). Only this peer's process is changed.
  'loopback-lan': () => {
    UDX.prototype.networkInterfaces = () => [{ name: 'lo', family: 4, internal: false, host: LOOPBACK }]
    return { ok: true }
  },
  status: (cmd) => ask('status', { host: cmd.host }),
  close: (cmd) => ask('close', { host: cmd.host }),
  relay: (cmd) => {
    if (cmd.relayStandIn === true) standInForRelay()
    return ask('relay', { key: cmd.key, appKey: b4a.from(cmd.appKey, 'hex') })
  },
  // fail-next-dial arms the next dial of this peer to fail with a code, as a hole punch that fails does (test only;
  // interop/relay_test.go). A code that is not a string is refused.
  'fail-next-dial': (cmd) => {
    if (typeof cmd.code !== 'string' || cmd.code === '') return { ok: false, code: 'PEER', detail: 'fail-next-dial needs a code' }
    failNextDial = cmd.code
    return { ok: true }
  },
  open: (cmd) => openConn(cmd.port),
  send: (cmd) => sendBytes(cmd.conn, cmd.data),
  udp: (cmd) => sendDatagram(cmd.port, cmd.data, cmd.waitMs),
  'close-conn': (cmd) => {
    const conn = conns.get(cmd.conn)
    if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
    conns.delete(cmd.conn)
    conn.socket.destroy()
    return { ok: true }
  },
  // drop-transport ends the transport of each DHT connection this peer dialed, and leaves the streams open: the engine's
  // session detaches and it reconnects (test only; interop/resume_test.go).
  'drop-transport': () => {
    for (const conn of [...dialed]) conn.destroy()
    dialed.clear()
    return { ok: true }
  },
  // pause-conn and resume-conn stop and restart the reads of a local socket: a paused socket is a slow reader, so the
  // engine's stream behind it fills and waits (test only; interop/direct_test.go). write sends without waiting for the
  // echo, and read waits for bytes that send did not ask for.
  'pause-conn': (cmd) => {
    const conn = conns.get(cmd.conn)
    if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
    conn.socket.pause()
    return { ok: true }
  },
  'resume-conn': (cmd) => {
    const conn = conns.get(cmd.conn)
    if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
    conn.socket.resume()
    return { ok: true }
  },
  write: (cmd) => {
    const conn = conns.get(cmd.conn)
    if (conn === undefined) return { ok: false, code: 'PEER', detail: 'no such connection' }
    conn.socket.write(b4a.from(cmd.data, 'base64'))
    return { ok: true }
  },
  read: (cmd) => readBytes(cmd.conn, cmd.bytes),
  // vpn-start makes the engine's VPN front for the services given (lib/engine.js vpnStart). Its port is an event.
  'vpn-start': (cmd) =>
    ask('vpn.start', {
      services: cmd.services.map((s) => ({ host: s.host, service: s.service, address: s.address, port: s.port })),
      dnsUpstream: []
    })
}

async function run(cmd) {
  const handler = Object.prototype.hasOwnProperty.call(commands, cmd.cmd) ? commands[cmd.cmd] : undefined
  if (handler === undefined) return { ok: false, code: 'PEER', detail: 'unknown command' }
  return handler(cmd)
}

function dispatch(line) {
  let cmd
  try {
    cmd = JSON.parse(line)
  } catch {
    write({ ok: false, code: 'PEER', detail: 'a line is not JSON' })
    return
  }
  let result
  try {
    result = run(cmd)
  } catch {
    result = Promise.resolve({ ok: false, code: 'PEER', detail: 'the command failed' })
  }
  result
    .then((reply) => write({ id: cmd.id, ...reply }))
    .catch(() => write({ id: cmd.id, ok: false, code: 'PEER', detail: 'the command failed' }))
}

let stopping = null

function shutdown() {
  if (stopping !== null) return stopping
  stopping = (async () => {
    for (const conn of conns.values()) conn.socket.destroy()
    conns.clear()
    if (udp !== null) await udp.close().catch(() => {})
    await engine.close()
    Bare.exit(0)
  })()
  return stopping
}

let pending = ''
stdin.on('data', (chunk) => {
  pending += b4a.toString(chunk)
  let end = pending.indexOf('\n')
  while (end >= 0) {
    const line = pending.slice(0, end)
    pending = pending.slice(end + 1)
    if (line.trim() !== '') dispatch(line)
    end = pending.indexOf('\n')
  }
})
stdin.on('end', shutdown)
stdin.on('close', shutdown)

write({ ready: true, role: 'engine' })
