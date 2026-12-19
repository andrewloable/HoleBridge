// Tests for the relay key in the engine (lib/relay.js): the member key pair as the DHT default key pair,
// the relayThrough policy, a relayed connect through a blind-relay server on a testnet, and the one retry
// with the relay forced after a failed punch (shouldForceRelay).
const test = require('brittle')
const b4a = require('b4a')
const DHT = require('hyperdht')
const createTestnet = require('hyperdht/testnet')
const BlindRelay = require('blind-relay')
const UDX = require('udx-native')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost, createEchoServer } = require('./helpers/fake-host.js')
const keys = require('../lib/keys.js')
const { connectDirect } = require('../lib/connect.js')
const { createDht, relayPolicy, shouldForceRelay } = require('../lib/relay.js')

// SETTLE bounds each wait; CONNECT_SETTLE bounds a connect, which derives keys (Argon2id) before it dials.
const SETTLE = 10000
const CONNECT_SETTLE = 30000

// The first relay vector: its application key, its member and server public keys. Its normalized key is
// 7KQM4X9TR, so RELAY_KEY, typed with dashes, must derive the same keys (normalization, docs/security.md).
const vectors = load('key-derivation.json')
const appKey = hex(vectors.keys[0].appKey)
const RELAY = vectors.relayKeys[0]
const RELAY_KEY = '7KQ-M4X-9TR'
const memberKey = hex(RELAY.publicKeys.member)
const serverKey = hex(RELAY.publicKeys.server)
// The host key the fake host listens under, as connect.test.js uses it.
const TEST_KEY = '7KQ-M4X-9TR'

// within rejects if promise has not settled within ms, so a step that never finishes fails its test.
function within(promise, what, ms = SETTLE) {
  let timer
  const timeout = new Promise((resolve, reject) => {
    timer = setTimeout(() => reject(new Error(`${what} did not finish within ${ms} ms`)), ms)
  })
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer))
}

// until polls check every 100 ms and rejects if it is still false after ms.
async function until(check, what, ms = SETTLE) {
  const deadline = Date.now() + ms
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`${what} did not happen within ${ms} ms`)
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
}

// hbRejection resolves to the error fn rejects with, which must carry an HB code. Any other error, such as
// the stub's 'not implemented', is thrown, so the test fails with that message and not with a code check.
async function hbRejection(fn) {
  let err = null
  try {
    await fn()
  } catch (e) {
    err = e
  }
  if (err && !err.code) throw err
  return err
}

// catchThrows runs a test body so that a throw fails only that test. brittle ends the whole run when a body
// throws, and the stub throws 'not implemented' until the IMPL task lands.
function catchThrows(fn) {
  return async (t) => {
    try {
      await fn(t)
    } catch (err) {
      t.fail(err.message)
    }
  }
}

// sameKey is true when got is the 32-byte key want (a policy returns null when it offers no relay).
function sameKey(got, want) {
  return got !== null && got !== undefined && b4a.equals(got, want)
}

// withTestnet runs fn with a testnet and destroys it afterwards, also when fn throws.
async function withTestnet(fn) {
  const testnet = await createTestnet(5)
  try {
    return await fn({ testnet })
  } finally {
    await testnet.destroy()
  }
}

// startRelay runs a blind-relay server on the testnet under the relay server key pair. Its firewall admits
// only the member key, as a relay does (docs/security.md, Relay keys). Its stats count the sessions it accepted.
async function startRelay(testnet, pairs) {
  const udx = new UDX()
  const server = new BlindRelay.Server({
    createStream: (opts) => udx.createStream(1 + Math.floor(Math.random() * 0x7ffffffe), opts)
  })
  const dht = new DHT({ bootstrap: testnet.bootstrap })
  const node = dht.createServer(
    { firewall: (remotePublicKey) => !b4a.equals(remotePublicKey, pairs.member.publicKey) },
    (socket) => server.accept(socket)
  )
  try {
    await dht.fullyBootstrapped()
    await node.listen(pairs.server)
  } catch (err) {
    await node.close()
    await dht.destroy()
    throw err
  }
  return {
    stats: server.stats,
    close: async () => {
      await server.close()
      await node.close()
      await dht.destroy()
    }
  }
}

// startSilentHost runs a DHT server under the host key pair that accepts every connection and never sends a byte, so a
// dial to the host key connects and then waits for a handshake that does not come. Its sockets' errors are ignored.
async function startSilentHost(testnet, hostPair) {
  const dht = new DHT({ bootstrap: testnet.bootstrap })
  const node = dht.createServer({}, (socket) => socket.on('error', () => {}))
  try {
    await dht.fullyBootstrapped()
    await node.listen(hostPair)
  } catch (err) {
    await node.close()
    await dht.destroy()
    throw err
  }
  return {
    close: async () => {
      await node.close()
      await dht.destroy()
    }
  }
}

// recordConnects wraps dht.connect so that each call's options are kept. The call still goes through.
function recordConnects(dht) {
  const calls = []
  const connect = dht.connect.bind(dht)
  dht.connect = (publicKey, opts) => {
    calls.push(opts || {})
    return connect(publicKey, opts)
  }
  return calls
}

// readBytes resolves with the first n bytes that stream delivers.
function readBytes(stream, n) {
  return new Promise((resolve, reject) => {
    const parts = []
    let total = 0
    stream.on('error', reject)
    stream.on('data', (chunk) => {
      if (total >= n) return
      parts.push(chunk)
      total += chunk.length
      if (total >= n) resolve(b4a.concat(parts))
    })
  })
}

// payloadOf returns n bytes in a pattern that repeats every 251 bytes, so a shifted or lost byte shows.
function payloadOf(n) {
  const out = b4a.alloc(n)
  for (let i = 0; i < n; i++) out[i] = i % 251
  return out
}

test('with a relay key, the DHT default key pair is the member key pair', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
    try {
      t.ok(
        b4a.equals(dht.defaultKeyPair.publicKey, memberKey),
        'defaultKeyPair.publicKey is the member public key of the relay vector'
      )
    } finally {
      await dht.destroy()
    }
  })
}))

test('relayPolicy offers the relay key when forced or when the DHT is randomized, and null otherwise', catchThrows(async (t) => {
  const dht = { randomized: false }
  const policy = relayPolicy({ relayServerPublicKey: serverKey, dht })
  t.is(typeof policy, 'function', 'relayPolicy returns a function')
  t.ok(sameKey(policy(true), serverKey), 'forced: the relay key')
  t.is(policy(false), null, 'not forced and not randomized: null')
  t.is(policy(), null, 'no argument counts as not forced: null')
  // The policy reads dht.randomized at each call, so a connect made later sees the NAT as it is then.
  dht.randomized = true
  t.ok(sameKey(policy(false), serverKey), 'randomized NAT: the relay key')
  t.ok(sameKey(policy(), serverKey), 'randomized NAT with no argument: the relay key')
}))

test('a relayed connect dials the relay under the member key and reaches the fake host', catchThrows(async (t) => {
  const echo = await createEchoServer()
  try {
    await withTestnet(async ({ testnet }) => {
      const pairs = await keys.deriveRelay(RELAY_KEY, appKey)
      const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
      // connectDirect calls the policy with no force, so the DHT reports a randomized NAT: the policy offers
      // the relay. The client DHT is created before the servers, so its cleanup runs last.
      Object.defineProperty(dht, 'randomized', { value: true })
      const relay = await startRelay(testnet, pairs)
      const fake = await createFakeHost({
        testnet,
        key: TEST_KEY,
        appKey,
        services: [{ name: 'web', kind: 'http', target: { port: echo.port } }]
      })
      let session = null
      try {
        session = await within(
          connectDirect({ dht, key: TEST_KEY, appKey, relayKey: RELAY_KEY }),
          'connectDirect with a relay key',
          CONNECT_SETTLE
        )
        await until(() => relay.stats.sessions.accepted >= 1, 'the relay to accept the member key dial')
        const payload = payloadOf(1024)
        const stream = await within(session.open('web'), 'the open of web')
        stream.write(payload)
        const echoed = await within(readBytes(stream, payload.length), 'the echo')
        t.ok(b4a.equals(echoed, payload), 'the data reaches the fake host')
        // The route is direct because this fake host never sets the relayed flag (its handshake flags are 0), and the
        // direct path wins on the testnet. The relayed route is shown end to end by interop/relay_test.go.
        t.is(session.route, 'direct', 'the route is direct on the testnet')
      } finally {
        if (session) session.destroy()
        await fake.close()
        await relay.close()
        await dht.destroy()
      }
    })
  } finally {
    await echo.close()
  }
}))

test('without a relay key, the default key pair is not the member key and dht.connect gets no relayThrough', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const dht = await createDht({ bootstrap: testnet.bootstrap, appKey })
    const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey })
    const calls = recordConnects(dht)
    let session = null
    try {
      t.ok(!b4a.equals(dht.defaultKeyPair.publicKey, memberKey), 'the default key pair is not the member key pair')
      session = await within(
        connectDirect({ dht, key: TEST_KEY, appKey }),
        'connectDirect without a relay key',
        CONNECT_SETTLE
      )
      t.is(calls.length, 1, 'connectDirect dials once')
      t.absent(calls[0].relayThrough, 'dht.connect gets no relayThrough')
    } finally {
      if (session) session.destroy()
      await fake.close()
      await dht.destroy()
    }
  })
}))

test('createDht rejects a relay key that is not 9 symbols with HB-KEY-INVALID', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const err = await hbRejection(() => createDht({ bootstrap: testnet.bootstrap, relayKey: '7KQ-M4X', appKey }))
    t.is(err && err.code, 'HB-KEY-INVALID', 'the code is HB-KEY-INVALID')
  })
}))

// The four HyperDHT codes after which connectDirect dials once more with the relay forced (lib/relay.js FORCE_RELAY_CODES).
const FORCE_CODES = ['HOLEPUNCH_ABORTED', 'HOLEPUNCH_DOUBLE_RANDOMIZED_NATS', 'CANNOT_HOLEPUNCH', 'REMOTE_NOT_HOLEPUNCHABLE']

// failFirstHostDial wraps dht.connect so that the first dial to the host key is destroyed with code, on the next
// tick. Dials to other keys (the relay, which HyperDHT itself dials) go through untouched and are not recorded.
// The returned array has the options of every dial to the host key, in order.
function failFirstHostDial(dht, code, hostPublicKey) {
  const calls = []
  const real = dht.connect.bind(dht)
  dht.connect = (pk, opts) => {
    const stream = real(pk, opts)
    if (!b4a.equals(pk, hostPublicKey)) return stream
    calls.push(opts || {})
    if (calls.length === 1) setImmediate(() => stream.destroy(Object.assign(new Error(code), { code })))
    return stream
  }
  return calls
}

// failFirstHostDialAfterAndHangRetry wraps dht.connect like failFirstHostDial, but the first dial to the host key is
// destroyed with code only after delayMs. Every later dial to the host key is the real one, and nothing answers its
// handshake (startSilentHost), so only lookupTimeout ends it. The returned array has the options of every dial to the
// host key, in order. calls.firstDialAt is the time of the first dial, the moment connectDirect's own clock starts
// (after its key derivations).
function failFirstHostDialAfterAndHangRetry(dht, code, hostPublicKey, delayMs) {
  const calls = []
  const real = dht.connect.bind(dht)
  dht.connect = (pk, opts) => {
    const stream = real(pk, opts)
    if (!b4a.equals(pk, hostPublicKey)) return stream
    calls.push(opts || {})
    if (calls.length === 1) {
      calls.firstDialAt = Date.now()
      setTimeout(() => stream.destroy(Object.assign(new Error(code), { code })), delayMs)
    }
    return stream
  }
  return calls
}

test('T0: shouldForceRelay is true for the four punch-failure codes and false for every other error', catchThrows(async (t) => {
  for (const code of FORCE_CODES) t.is(shouldForceRelay({ code }), true, `${code} forces the relay`)
  for (const code of ['PEER_NOT_FOUND', 'PEER_CONNECTION_FAILED', 'ETIMEDOUT', 'RELAY_ABORTED']) {
    t.is(shouldForceRelay({ code }), false, `${code} does not force the relay`)
  }
  t.is(shouldForceRelay(new Error('no code')), false, 'an error with no code does not force the relay')
  t.is(shouldForceRelay(null), false, 'null does not force the relay')
  t.is(shouldForceRelay(undefined), false, 'undefined does not force the relay')
}))

// T1 (regression): a punch failure on the first dial is retried once through the relay, for each of the four codes.
for (const code of FORCE_CODES) {
  test(`T1: a first dial that fails with ${code} is retried once with the relay forced`, catchThrows(async (t) => {
    await withTestnet(async ({ testnet }) => {
      const pairs = await keys.deriveRelay(RELAY_KEY, appKey)
      const hostKey = (await keys.derive(TEST_KEY, appKey)).host.publicKey
      const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
      // The relay runs, so the forced retry has a relay to reach. The client DHT is created before the servers,
      // so its cleanup runs last.
      const relay = await startRelay(testnet, pairs)
      const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey })
      const calls = failFirstHostDial(dht, code, hostKey)
      let session = null
      try {
        session = await within(
          connectDirect({ dht, key: TEST_KEY, appKey, relayKey: RELAY_KEY }),
          'connectDirect whose first dial fails',
          CONNECT_SETTLE
        )
        t.is(calls.length, 2, 'connectDirect dials the host twice')
        t.is(typeof calls[0].relayThrough, 'function', 'the first dial gets the relay policy')
        t.ok(sameKey(calls[1].relayThrough, pairs.server.publicKey), 'the retry is forced to the relay server key')
      } finally {
        if (session) session.destroy()
        await fake.close()
        await relay.close()
        await dht.destroy()
      }
    })
  }))
}

test('T2: a first dial that fails with PEER_NOT_FOUND is not retried', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const hostKey = (await keys.derive(TEST_KEY, appKey)).host.publicKey
    const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
    const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey })
    const calls = failFirstHostDial(dht, 'PEER_NOT_FOUND', hostKey)
    try {
      const err = await hbRejection(() =>
        within(connectDirect({ dht, key: TEST_KEY, appKey, relayKey: RELAY_KEY }), 'connectDirect', CONNECT_SETTLE)
      )
      t.is(err && err.code, 'HB-LOOKUP-TIMEOUT', 'the connect rejects with HB-LOOKUP-TIMEOUT')
      t.is(calls.length, 1, 'exactly one dial to the host')
    } finally {
      await fake.close()
      await dht.destroy()
    }
  })
}))

test('T3: a first dial that already offered the relay is not retried', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const hostKey = (await keys.derive(TEST_KEY, appKey)).host.publicKey
    const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
    // A randomized NAT: the policy offers the relay on the first dial, so the retry would add nothing.
    Object.defineProperty(dht, 'randomized', { value: true })
    const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey })
    const calls = failFirstHostDial(dht, 'HOLEPUNCH_ABORTED', hostKey)
    try {
      const err = await hbRejection(() =>
        within(connectDirect({ dht, key: TEST_KEY, appKey, relayKey: RELAY_KEY }), 'connectDirect', CONNECT_SETTLE)
      )
      t.is(err && err.code, 'HB-LOOKUP-TIMEOUT', 'the connect rejects with HB-LOOKUP-TIMEOUT')
      t.is(calls.length, 1, 'exactly one dial to the host')
    } finally {
      await fake.close()
      await dht.destroy()
    }
  })
}))

test('T4: without a relay key a failed first dial is not retried and gets no relayThrough', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const hostKey = (await keys.derive(TEST_KEY, appKey)).host.publicKey
    const dht = await createDht({ bootstrap: testnet.bootstrap, appKey })
    const fake = await createFakeHost({ testnet, key: TEST_KEY, appKey })
    const calls = failFirstHostDial(dht, 'HOLEPUNCH_ABORTED', hostKey)
    try {
      const err = await hbRejection(() =>
        within(connectDirect({ dht, key: TEST_KEY, appKey }), 'connectDirect', CONNECT_SETTLE)
      )
      t.is(err && err.code, 'HB-LOOKUP-TIMEOUT', 'the connect rejects with HB-LOOKUP-TIMEOUT')
      t.is(calls.length, 1, 'exactly one dial to the host')
      t.absent(calls[0].relayThrough, 'the dial gets no relayThrough')
    } finally {
      await fake.close()
      await dht.destroy()
    }
  })
}))

// T5u: the retry gets only the rest of lookupTimeout. The first dial fails after 1500 ms and the retry hangs, so the
// retry's own timer ends the search: the whole search ends near 3000 ms, and the message names the retry's budget.
test('T5u: the retry gets only the rest of lookupTimeout', catchThrows(async (t) => {
  await withTestnet(async ({ testnet }) => {
    const hostPair = (await keys.derive(TEST_KEY, appKey)).host
    const silent = await startSilentHost(testnet, hostPair)
    const dht = await createDht({ bootstrap: testnet.bootstrap, relayKey: RELAY_KEY, appKey })
    const calls = failFirstHostDialAfterAndHangRetry(dht, 'HOLEPUNCH_ABORTED', hostPair.publicKey, 1500)
    try {
      const err = await hbRejection(() =>
        within(connectDirect({ dht, key: TEST_KEY, appKey, relayKey: RELAY_KEY, lookupTimeout: 3000 }), 'connectDirect', CONNECT_SETTLE)
      )
      // Measured from the first dial, not from the call: the key derivations before the first dial depend on the machine's speed.
      const elapsed = Date.now() - calls.firstDialAt
      t.is(err && err.code, 'HB-LOOKUP-TIMEOUT', 'the connect rejects with HB-LOOKUP-TIMEOUT')
      t.is(calls.length, 2, 'one retry: two dials to the host')
      t.ok(elapsed < 3000 + 700, `the whole search stays within lookupTimeout plus slack (${elapsed} ms)`)
      const budget = err && /within (\d+) ms/.exec(err.message)
      t.ok(budget && Number(budget[1]) <= 1600, `the retry gets the remainder, not lookupTimeout (message: ${err && err.message})`)
    } finally {
      await dht.destroy()
      await silent.close()
    }
  })
}))
