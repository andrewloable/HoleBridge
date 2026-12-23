// Tests for the host's identity (docs/designs/identity-pinning.md) and the PIN of a key (docs/designs/pin.md): the
// engine's side of both, driven with IPC frames against the fake host on a hyperdht testnet.
const test = require('brittle')
const b4a = require('b4a')
const createTestnet = require('hyperdht/testnet')
const { load, hex } = require('./helpers/vectors.js')
const { createFakeHost } = require('./helpers/fake-host.js')
const ipc = require('../lib/ipc.js')
const { checkIdentity } = require('../lib/identity.js')
const { createEngine } = require('../lib/engine.js')

const appKey = hex(load('key-derivation.json').keys[0].appKey)
const TEST_KEY = '7KQ-M4X-9TR'
const PIN = '48151623'
const [first, second] = load('identity.json')
const services = [{ name: 'web', kind: 'tcp', target: 'refuse' }]

// thrown returns what fn throws, or null.
function thrown(fn) {
  try {
    fn()
  } catch (err) {
    return err
  }
  return null
}

test('checkIdentity takes the proofs of the vectors, and refuses another identity, none, and a stale proof', (t) => {
  const offer = (v) => ({ key: hex(v.publicKey), proof: hex(v.proof) })
  const hash = hex(first.handshakeHash)
  t.is(checkIdentity('', offer(first), hash), first.publicKey, 'first contact')
  t.is(checkIdentity(first.publicKey, offer(first), hash), first.publicKey, 'the pinned identity')
  t.is(checkIdentity('', undefined, hash), '', 'a host without an identity, and nothing pinned')

  const other = thrown(() => checkIdentity(first.publicKey, offer(second), hex(second.handshakeHash)))
  t.is(other && other.code, 'HB-IDENTITY-CHANGED', 'another identity')
  t.is(other && other.identity, second.publicKey, 'and the error names it')
  const none = thrown(() => checkIdentity(first.publicKey, undefined, hash))
  t.is(none && none.code, 'HB-IDENTITY-CHANGED', 'none, where one is pinned')
  for (const pinned of ['', first.publicKey]) {
    const stale = thrown(() => checkIdentity(pinned, offer(first), hex(second.handshakeHash)))
    t.is(stale && stale.code, 'HB-IDENTITY-CHANGED', 'a proof of another session')
    t.is(stale && stale.identity, '', 'proves no identity')
  }
})

// withEngine runs fn with a fake host with the given options and an engine on one testnet. connect(over) sends a
// connect request and resolves with the reply; events(name) lists the bodies of the events of that name so far.
async function withEngine(options, fn) {
  const testnet = await createTestnet(5)
  const host = await createFakeHost({ testnet, key: TEST_KEY, appKey, services, ...options })
  const out = []
  const engine = createEngine({ send: (frame) => out.push(ipc.decode(frame)), testnetBootstrap: testnet.bootstrap })
  let id = 0
  const connect = async (over = {}) => {
    const body = {
      host: 'home',
      key: TEST_KEY,
      appKey,
      lan: { addresses: [], port: 0, discoveryPort: 0 },
      ports: [],
      bind: '127.0.0.1',
      identity: '',
      pin: '',
      ...over
    }
    await engine.receive(ipc.encode({ name: 'connect', id: ++id, body }))
    return out.find((m) => m.name === 'reply' && m.id === id).body
  }
  const events = (name) => out.filter((m) => m.id === 0 && m.name === name).map((m) => m.body)
  try {
    await fn({ host, connect, events })
  } finally {
    await engine.close()
    await host.close()
    await testnet.destroy()
  }
}

test('the first identity is reported once, and the pinned one is accepted quietly', async (t) => {
  await withEngine({ identity: hex(first.seed) }, async ({ connect, events }) => {
    t.is((await connect()).ok, true, 'first contact')
    t.alike(events('identity'), [{ host: 'home', identity: first.publicKey, trusted: true }], 'the app can pin it')
    t.is((await connect({ host: 'again', identity: first.publicKey })).ok, true, 'the pinned identity')
    t.is(events('identity').length, 1, 'is no news')
  })
})

test('another identity, none, or a stale proof stops the connect before the PIN is sent', async (t) => {
  const cases = [
    { name: 'another', host: { identity: hex(second.seed) }, pinned: first.publicKey, proved: second.publicKey },
    { name: 'none', host: {}, pinned: first.publicKey, proved: '' },
    { name: 'a stale proof', host: { identity: hex(first.seed), staleProof: true }, pinned: '', proved: '' }
  ]
  for (const c of cases) {
    await withEngine({ ...c.host, pin: PIN }, async ({ host, connect, events }) => {
      const reply = await connect({ identity: c.pinned, pin: PIN })
      t.is(reply.code, 'HB-IDENTITY-CHANGED', c.name)
      t.is(reply.services.length, 0, 'no service is reported')
      t.alike(events('identity'), [{ host: 'home', identity: c.proved, trusted: false }], 'the app is told')
      t.is(events('services').length, 0, 'the service list is not used')
      t.is(host.pins.length, 0, 'the PIN stays here')
      if (c.proved !== '') t.is((await connect({ identity: c.proved, pin: PIN })).ok, true, 'trusting the new server')
    })
  }
})

test('a host that wants a PIN lists its services only for the right one', async (t) => {
  await withEngine({ pin: PIN, pinWait: 60 }, async ({ host, connect, events }) => {
    t.is((await connect()).code, 'HB-PIN-REQUIRED', 'without a PIN')
    t.is((await connect({ pin: '00000000' })).code, 'HB-PIN-WRONG', 'with a wrong one')
    t.alike(events('pin'), [{ host: 'home', wrong: false, wait: 0 }, { host: 'home', wrong: true, wait: 60 }], 'the app can ask for it')
    t.is(events('services').length, 0, 'no service name was sent')
    const reply = await connect({ pin: PIN })
    t.is(reply.ok, true, 'with the right one')
    t.alike(reply.services.map((s) => s.name), ['web'], 'the services arrive')
    t.alike(host.pins, ['00000000', PIN], 'each PIN went out once')
  })
})

test('a connect refuses an identity that is not hex of 32 bytes', async (t) => {
  await withEngine({}, async ({ connect }) => {
    t.is((await connect({ identity: b4a.toString(b4a.alloc(31), 'hex') })).code, 'HB-USAGE')
  })
})
