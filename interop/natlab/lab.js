// The NAT lab: a home server behind carrier NAT and a client that is at home or away, in Linux network namespaces.
// It runs the real holebridge host and relay and the app engine (interop/engine/engine-peer.js), each in its own
// namespace, and checks the LAN, direct and relay routes and a network switch. run.sh starts it in a container.
//
//   dht 11.0.0.2   relay 11.0.0.3          "the internet": bridge inet, 11.0.0.0/24
//        |                 |
//   -----+--------+--------+---------+------
//                 |                  |
//          carrier 11.0.0.4   mobile 11.0.0.5     the NATs under test: consistent or randomizing
//                 | 100.64.0.0/24    | 10.20.0.0/24
//          router 100.64.0.2         |                  the home router, always a consistent NAT; it also has
//                 |                  |                  a guest network, 192.168.60.0/24, with the client on it
//                 | 192.168.50.0/24  |
//     host .2 ----+---- client .3 -- client 10.20.0.2   the client uses one of its links at a time
//
// A consistent NAT is iptables MASQUERADE, which keeps one public port per local socket. A randomizing NAT is
// MASQUERADE --random-fully, which picks a new public port for each destination, as carrier NATs do.
//
// The internet's addresses are from a public block, not a documentation one, since hyperdht treats reserved addresses
// apart. Nothing leaves the namespaces.
//
// Keys are the test values of spec/vectors/key-derivation.json. They reach the programs in files and over stdin.
const { spawn, execFileSync } = require('child_process')
const crypto = require('crypto')
const fs = require('fs')
const net = require('net')
const dgram = require('dgram')
const path = require('path')
const readline = require('readline')

const ROOT = path.join(__dirname, '..', '..')
const ENGINE = path.join(ROOT, 'app', 'engine')
const BIN = path.join(ROOT, 'holebridge')
const WORK = '/work'
const BOOT_PORT = 49737
const TCP_PORT = 7001
const UDP_PORT = 7002

async function dhtRole() {
  const createTestnet = require(path.join(ENGINE, 'node_modules', 'hyperdht', 'testnet.js'))
  const testnet = await createTestnet(6, { host: '11.0.0.2', port: BOOT_PORT })
  console.log('ready ' + testnet.bootstrap.map((b) => `${b.host}:${b.port}`).join(','))
}

function echoRole() {
  net.createServer((s) => s.on('error', () => {}).pipe(s)).listen(TCP_PORT, '127.0.0.1')
  const u = dgram.createSocket('udp4')
  u.on('message', (m, from) => u.send(m, from.port, from.address))
  u.bind(UDP_PORT, '127.0.0.1', () => console.log('ready'))
}

function sh(line) {
  execFileSync('sh', ['-ec', line], { stdio: ['ignore', 'ignore', 'inherit'] })
}

const children = new Set()

function start(ns, name, argv, env = {}) {
  const log = fs.openSync(path.join(WORK, `${name}.log`), 'a')
  const child = spawn('ip', ['netns', 'exec', ns, ...argv], {
    stdio: ['pipe', 'pipe', log],
    env: { ...process.env, ...env },
    cwd: path.join(ROOT, 'interop', 'engine')
  })
  fs.closeSync(log)
  children.add(child)
  child.once('exit', () => children.delete(child))
  child.lines = readline.createInterface({ input: child.stdout })
  return child
}

function stop(child) {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve()
  return new Promise((resolve) => {
    const hard = setTimeout(() => child.kill('SIGKILL'), 5000)
    child.once('exit', () => {
      clearTimeout(hard)
      resolve()
    })
    child.kill('SIGTERM')
  })
}

function within(ms, what, promise) {
  let timer
  const late = new Promise((resolve, reject) => {
    timer = setTimeout(() => reject(new Error(`${what}: nothing after ${ms / 1000} s`)), ms)
  })
  return Promise.race([promise, late]).finally(() => clearTimeout(timer))
}

function line(child, what, pattern) {
  return within(60000, what, new Promise((resolve, reject) => {
    child.lines.on('line', (l) => pattern.test(l) && resolve(l))
    child.once('exit', (code) => reject(new Error(`${what}: exited with ${code}`)))
  }))
}

function buildNetwork() {
  const veth = (a, ifa, b, ifb) => `ip link add v0 type veth peer name v1; ip link set v0 netns ${a} name ${ifa}; ip link set v1 netns ${b} name ${ifb};`
  const up = (ns, dev, addr) => `ip -n ${ns} ${addr ? `addr add ${addr} dev ${dev}; ip -n ${ns}` : ''} link set ${dev} up;`
  sh(['inet', 'dht', 'relay', 'carrier', 'mobile', 'router', 'home', 'host', 'client']
    .map((ns) => `ip netns add ${ns}; ip -n ${ns} link set lo up; ip netns exec ${ns} sysctl -qw net.ipv4.ip_forward=1`).join('\n'))
  for (const br of ['inet', 'home']) sh(`ip -n ${br} link add br0 type bridge; ip -n ${br} link set br0 up`)
  const plug = (ns, dev, addr, bridge) => sh(`${veth(ns, dev, bridge, `p-${ns}-${dev}`.slice(0, 15))} ${up(ns, dev, addr)}
    ip -n ${bridge} link set ${`p-${ns}-${dev}`.slice(0, 15)} master br0 up`)
  plug('dht', 'e0', '11.0.0.2/24', 'inet')
  plug('relay', 'e0', '11.0.0.3/24', 'inet')
  plug('carrier', 'wan', '11.0.0.4/24', 'inet')
  plug('mobile', 'wan', '11.0.0.5/24', 'inet')
  plug('router', 'lan', '192.168.50.1/24', 'home')
  plug('host', 'e0', '192.168.50.2/24', 'home')
  plug('client', 'home', '192.168.50.3/24', 'home')
  sh(`${veth('router', 'guest', 'client', 'guest')} ${up('router', 'guest', '192.168.60.1/24')} ${up('client', 'guest', '192.168.60.3/24')}`)
  sh(`${veth('carrier', 'lan', 'router', 'wan')} ${up('carrier', 'lan', '100.64.0.1/24')} ${up('router', 'wan', '100.64.0.2/24')}`)
  sh(`${veth('mobile', 'lan', 'client', 'away')} ${up('mobile', 'lan', '10.20.0.1/24')} ${up('client', 'away', '10.20.0.2/24')}`)
  sh('ip -n router route add default via 100.64.0.1; ip -n host route add default via 192.168.50.1')
  nat('router', false)
}

// nat makes ns masquerade out of its wan link, and drop what no connection of its own asked for.
function nat(ns, randomizing) {
  const x = `ip netns exec ${ns} iptables`
  sh(`${x} -t nat -F; ${x} -F; ${x} -t nat -A POSTROUTING -o wan -j MASQUERADE ${randomizing ? '--random-fully' : ''}
    ${x} -A FORWARD -i wan -m conntrack --ctstate NEW,INVALID -j DROP; ${x} -A INPUT -i wan -m conntrack --ctstate NEW,INVALID -j DROP
    ip netns exec ${ns} conntrack -F 2>/dev/null || true`)
}

// place puts the client on one of its links, as leaving the house does.
const gateways = { home: '192.168.50.1', guest: '192.168.60.1', away: '10.20.0.1' }
function place(where) {
  for (const link in gateways) if (link !== where) sh(`ip -n client link set ${link} down`)
  sh(`ip -n client link set ${where} up; ip -n client route replace default via ${gateways[where]}`)
}

const vectors = JSON.parse(fs.readFileSync(path.join(ROOT, 'spec', 'vectors', 'key-derivation.json')))
const appKey = vectors.keys[0].appKey
const text = (hex) => Buffer.from(hex, 'hex').toString()
const hostKey = text(vectors.keys[0].normalized)
const relayKey = vectors.relayKeys.filter((k) => k.appKey === appKey).map((k) => text(k.normalized)).find((k) => k !== hostKey)

const write = (dir, name, body) => {
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 })
  fs.writeFileSync(path.join(dir, name), body, { mode: 0o600 })
}

async function startHost(withRelay) {
  const dir = path.join(WORK, 'host')
  write(dir, 'app.key', appKey + '\n')
  write(dir, 'host.json', JSON.stringify({
    key: hostKey,
    services: {
      echo: { target: `127.0.0.1:${TCP_PORT}`, kind: 'tcp' },
      dgram: { target: `127.0.0.1:${UDP_PORT}`, kind: 'udp' }
    },
    lan: {},
    ...(withRelay ? { relay: relayKey } : {})
  }))
  const host = start('host', 'host', [BIN, '--config', dir, 'host'], { HOLEBRIDGE_BOOTSTRAP: `11.0.0.2:${BOOT_PORT}` })
  await line(host, 'the host', /^Hosting/)
  return host
}

// A client is one run of the app engine: a cold start.
async function startClient(withRelay) {
  const child = start('client', 'client', [path.join(ENGINE, 'node_modules', 'bare', 'bin', 'bare'), 'engine-peer.js', '--bootstrap', `11.0.0.2:${BOOT_PORT}`])
  const waiting = new Map()
  let next = 1
  const client = { events: [], stop: () => stop(child) }
  const ready = line(child, 'the engine', /"ready":true/)
  child.lines.on('line', (l) => {
    const m = JSON.parse(l)
    if (m.event) client.events.push(m)
    else if (waiting.has(m.id)) waiting.get(m.id)(m)
  })
  client.ask = (cmd, body = {}) => {
    const id = next++
    const reply = new Promise((resolve) => waiting.set(id, resolve))
    child.stdin.write(JSON.stringify({ id, cmd, ...body }) + '\n')
    return within(90000, cmd, reply)
  }
  await ready
  if (withRelay) must(await client.ask('relay', { key: relayKey, appKey }), 'relay')
  client.connect = (lan) => client.ask('connect', { host: 'server', key: hostKey, appKey, ...(lan ? { lan } : {}) })
  return client
}

function must(reply, what) {
  if (!reply.ok) throw new Error(`${what}: ${reply.code} ${reply.detail || ''}`)
  return reply
}

function same(got, want, what) {
  if (got !== want) throw new Error(`${what}: got ${got}, want ${want}`)
}

async function echoBoth(client, reply) {
  const port = (name) => reply.ports.find((p) => p.service === name).port
  const bytes = crypto.randomBytes(32 << 10).toString('base64')
  const { conn } = must(await client.ask('open', { port: port('echo') }), 'open')
  same(must(await client.ask('send', { conn, data: bytes }), 'TCP echo').data, bytes, 'TCP echo')
  const query = crypto.randomBytes(64).toString('base64')
  // a datagram that the network drops stays lost, so a client of a UDP service asks again, as DNS does
  const ask = () => client.ask('udp', { port: port('dgram'), data: query })
  let answer = await Promise.race([ask(), new Promise((resolve) => setTimeout(resolve, 1000))])
  if (!answer) answer = await ask()
  same(must(answer, 'UDP echo').data, query, 'UDP echo')
  return conn
}

const LAN = { addresses: ['192.168.50.2'], port: 27421, discoveryPort: 27420 }

// connectOnce is one cold start: a new engine connects, uses both services and stops.
async function connectOnce(withRelay, lan) {
  const client = await startClient(withRelay)
  try {
    let began
    let reply
    // a host takes a moment to announce itself after it says it is hosting; the app would retry too
    for (let i = 0; i < 10; i++) {
      began = Date.now()
      reply = await client.connect(lan)
      if (reply.ok || !/PEER_NOT_FOUND/.test(reply.detail)) break
      await client.ask('close', { host: 'server' })
      await new Promise((resolve) => setTimeout(resolve, 1000))
    }
    const ms = Date.now() - began
    // a session that connects must carry data at once: one that has lost its path recovers by itself after 13 s
    if (reply.ok) await within(5000, `a ${reply.route} session's first bytes`, echoBoth(client, reply))
    return { ...reply, ms }
  } finally {
    await client.stop()
  }
}

const seconds = (ms) => (ms / 1000).toFixed(1) + ' s'

// Each scenario returns what it measured. relay: the key is set on both sides. home and away: the NAT randomizes.
const scenarios = [
  { id: 'L1', what: 'client at home, LAN route', where: 'home', run: async () => {
    const r = must(await connectOnce(false, LAN), 'connect')
    same(r.route, 'lan', 'route')
    return seconds(r.ms)
  } },
  { id: 'L1a', what: 'first connect ever, at home: the client knows no address or port of the host', where: 'home', run: async () => {
    const r = must(await connectOnce(false), 'connect')
    same(r.route, 'direct', 'route')
    return seconds(r.ms)
  } },
  { id: 'L1s', what: 'client at home, the host has a new address, 20 cold starts: the search finds it at .2', where: 'home', run: () => search(20) },
  { id: 'L1t', what: 'the same with the host at .250', where: 'home', at: '192.168.50.250', run: () => search(20) },
  { id: 'L1b', what: 'client on the guest network at home, where the search of its own network finds nothing', where: 'guest', run: async () => {
    const r = must(await connectOnce(false), 'connect')
    same(r.route, 'direct', 'route')
    return seconds(r.ms)
  } },
  { id: 'L2', what: 'client away, consistent NATs, no relay: direct', where: 'away', run: async () => {
    const r = must(await connectOnce(false), 'connect')
    same(r.route, 'direct', 'route')
    return seconds(r.ms)
  } },
  { id: 'L2i', what: 'a host that nobody calls for 20 s at a time, behind routers that forget a UDP path after 10 s', where: 'away', forget: 10, run: async () => {
    const got = []
    for (let i = 0; i < 6; i++) {
      await new Promise((resolve) => setTimeout(resolve, 20000))
      got.push(must(await connectOnce(false), `connect ${i + 1} of 6`).ms)
    }
    const all = got.map(seconds).join(', ')
    if (Math.max(...got) > 2000) throw new Error(`a connect took over 2 s: ${all}`)
    return all
  } },
  { id: 'L2n', what: 'the home line gets a new public address while the host runs', where: 'away', run: async () => {
    must(await connectOnce(false), 'connect before')
    sh(`ip -n carrier addr flush dev wan; ip -n carrier addr add 11.0.0.6/24 dev wan; ip netns exec carrier conntrack -F 2>/dev/null || true`)
    try {
      await new Promise((resolve) => setTimeout(resolve, 15000))
      return seconds(must(await connectOnce(false), 'connect after').ms)
    } finally {
      sh(`ip -n carrier addr flush dev wan; ip -n carrier addr add 11.0.0.4/24 dev wan; ip netns exec carrier conntrack -F 2>/dev/null || true`)
    }
  } },
  { id: 'L2m', what: 'client away on a link like mobile data (60 ms each way, 20 ms jitter, 1% loss), no relay', where: 'away', slow: true, run: () => coldStarts(50) },
  { id: 'L3', what: 'randomizing NAT at both ends, relay set: relay', where: 'away', relay: true, home: true, away: true, run: async () => {
    const r = must(await connectOnce(true), 'connect')
    same(r.route, 'relay', 'route')
    return seconds(r.ms)
  } },
  { id: 'L4', what: 'the same without a relay: refused', where: 'away', home: true, away: true, run: async () => {
    const r = await connectOnce(false)
    if (r.ok) throw new Error(`it connected (${r.route}): these NATs do not need a relay`)
    if (!/HOLEPUNCH/.test(r.detail)) throw new Error(`it failed before the hole punch: ${r.code} ${r.detail}`)
    return `${r.code} (${/\((.*)\)/.exec(r.detail)[1]})`
  } },
  { id: 'L4a', what: 'only the client\'s NAT randomizes, no relay: how often a first try gets through', where: 'away', away: true, run: () => many(8, false) },
  { id: 'L4b', what: 'only the home NAT randomizes, no relay: how often a first try gets through', where: 'away', home: true, run: () => many(8, false) },
  { id: 'L5a', what: 'only the client\'s NAT randomizes, relay set', where: 'away', relay: true, away: true, run: () => many(10, true) },
  { id: 'L5b', what: 'only the home NAT randomizes, relay set', where: 'away', relay: true, home: true, run: () => many(10, true) },
  { id: 'L6', what: 'a stream survives leaving the house', where: 'home', relay: true, home: true, away: true, run: () => leaveHome(1) },
  { id: 'L6m', what: 'a stream survives 20 switches between home and away, no relay', where: 'home', run: () => leaveHome(20) }
]

async function many(n, withRelay) {
  const got = []
  let refused = 0
  for (let i = 0; i < n; i++) {
    // HyperDHT lets a node punch at random once in 20 s, so tries in a row would measure that limit
    if (!withRelay && i > 0) await new Promise((resolve) => setTimeout(resolve, 21000))
    const r = await connectOnce(withRelay)
    if (!withRelay && /HOLEPUNCH/.test(r.detail)) refused++
    else got.push(must(r, `connect ${i + 1} of ${n}`))
  }
  return `${got.length} of ${n}${refused ? `, ${refused} punches failed` : ''}: ${got.map((r) => `${r.route} ${seconds(r.ms)}`).join(', ')}`
}

// coldStarts holds a slow link to the limits of docs/spike-m1.md: p50 10 s, p95 20 s, 95 of 100 get through.
async function coldStarts(n) {
  const got = []
  for (let i = 0; i < n; i++) {
    const r = await connectOnce(false).catch((err) => ({ ok: false, code: err.message }))
    if (r.ok) got.push(r.ms)
    else console.log(`     try ${i + 1}: ${r.code} ${r.detail || ''}`)
  }
  got.sort((a, b) => a - b)
  const at = (p) => got[Math.ceil(got.length * p) - 1]
  const line = `${got.length} of ${n}; p50 ${seconds(at(0.5))}, p95 ${seconds(at(0.95))}, longest ${seconds(at(1))}`
  if (got.length < n * 0.95 || at(0.5) > 10000 || at(0.95) > 20000) throw new Error(line)
  return line
}

async function search(n) {
  const got = []
  for (let i = 0; i < n; i++) {
    const r = must(await connectOnce(false, { ...LAN, addresses: ['192.168.50.77'] }), `connect ${i + 1} of ${n}`)
    same(r.route, 'lan', `route of connect ${i + 1}`)
    got.push(r.ms)
  }
  if (Math.max(...got) > 2000) throw new Error(`the slowest search took ${seconds(Math.max(...got))}, want at most 2 s`)
  return `${n} of ${n}, slowest ${seconds(Math.max(...got))}`
}

// leaveHome sends blocks to the echo service over one connection and checks every byte, while the client leaves and
// comes back. The stall of a switch is the longest a block took from it to the next one.
async function leaveHome(switches) {
  const client = await startClient(switches === 1)
  try {
    const reply = must(await client.connect(LAN), 'connect')
    same(reply.route, 'lan', 'route at home')
    const conn = await echoBoth(client, reply)
    const stalls = []
    for (let i = 0; i < 20 * (switches + 1); i++) {
      if (i > 0 && i % 20 === 0) {
        place(stalls.length % 2 === 0 ? 'away' : 'home')
        stalls.push(0)
      }
      const data = crypto.randomBytes(32 << 10).toString('base64')
      const began = Date.now()
      must(await client.ask('write', { conn, data }), 'write')
      let back = await client.ask('read', { conn, bytes: 32 << 10 })
      if (!back.ok && /timed out/.test(back.detail)) back = await client.ask('read', { conn, bytes: 32 << 10 })
      same(must(back, `block ${i}`).data, data, `block ${i}`)
      if (stalls.length > 0) stalls.push(Math.max(stalls.pop(), Date.now() - began))
    }
    const states = client.events.filter((e) => e.event === 'status' || e.route).map((e) => e.route || e.state)
    if (switches > 1) {
      stalls.sort((a, b) => a - b)
      return `every byte arrived; stall p50 ${seconds(stalls[switches / 2 - 1])}, p95 ${seconds(stalls[Math.ceil(switches * 0.95) - 1])}, longest ${seconds(stalls.at(-1))}`
    }
    return `stall ${seconds(stalls[0])}, routes ${states.join(' > ') || 'not reported'}`
  } finally {
    await client.stop()
  }
}

async function main() {
  const only = process.argv.slice(2)
  fs.mkdirSync(WORK, { recursive: true })
  write(path.join(WORK, 'relay'), 'app.key', appKey + '\n')
  write(path.join(WORK, 'relay'), 'relay.key', relayKey + '\n')
  buildNetwork()
  await line(start('dht', 'dht', ['node', __filename, 'dht']), 'the test DHT', /^ready/)
  await line(start('host', 'echo', ['node', __filename, 'echo']), 'the services', /^ready/)
  const relay = start('relay', 'relay', [BIN, '--config', path.join(WORK, 'relay'), 'relay'], { HOLEBRIDGE_BOOTSTRAP: `11.0.0.2:${BOOT_PORT}` })
  await line(relay, 'the relay', /^Public UDP .* firewalled=false randomized=false/)
  let failed = 0
  for (const s of scenarios) {
    if (only.length > 0 && !only.includes(s.id)) continue
    nat('carrier', s.home === true)
    nat('mobile', s.away === true)
    place(s.where)
    sh(`ip netns exec mobile tc qdisc del dev wan root 2>/dev/null || true; ip netns exec mobile tc qdisc del dev lan root 2>/dev/null || true`)
    if (s.slow) for (const dev of ['wan', 'lan']) sh(`ip netns exec mobile tc qdisc add dev ${dev} root netem delay 60ms 20ms loss 1%`)
    sh(`ip -n host addr flush dev e0; ip -n host addr add ${s.at || '192.168.50.2'}/24 dev e0; ip -n host route replace default via 192.168.50.1`)
    for (const ns of ['router', 'carrier']) {
      for (const [key, usual] of [['udp_timeout', 30], ['udp_timeout_stream', 120]]) sh(`ip netns exec ${ns} sysctl -qw net.netfilter.nf_conntrack_${key}=${s.forget || usual}`)
    }
    let host
    try {
      host = await startHost(s.relay === true)
      console.log(`PASS ${s.id} ${s.what}: ${await s.run()}`)
    } catch (err) {
      failed++
      console.log(`FAIL ${s.id} ${s.what}: ${err.message}`)
    }
    if (host) await stop(host)
  }
  for (const c of children) c.kill('SIGKILL')
  process.exit(failed === 0 ? 0 : 1)
}

function fail(err) {
  console.log(`FAIL lab: ${err.message}`)
  for (const c of children) c.kill('SIGKILL')
  process.exit(1)
}

// Roles this file also plays inside a namespace.
if (process.argv[2] === 'dht') dhtRole()
else if (process.argv[2] === 'echo') echoRole()
else main().catch((err) => fail(err))
