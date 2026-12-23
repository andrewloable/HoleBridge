// No log line carries a secret (HoleBridge-z4s.2, docs/security.md#rules-for-implementers): the M2 engine scenario
// suite (test/e2e.test.js) runs with every console channel captured, then no captured line may carry a key, an
// application key, a derived secret, a handoff or key link, a forwarded DNS name or payload bytes, in any encoding.
//
// The suite is required here, between the test that starts the capture and the test that checks it, so brittle runs
// its tests inside the capture. all.js requires this file just before e2e.test.js; the second require of e2e.test.js
// is served from the module cache, so the suite runs once.
//
// The engine logs only through lib/log.js, whose lines go to console.error. Its logger is at info and the engine
// calls only warn and error, so every line it writes is captured. Some e2e tests replace console.error with their own
// collector for a while; the capture keeps seeing those lines too (see capture()).
const test = require('brittle')
const b4a = require('b4a')
const { load, hex } = require('./helpers/vectors.js')
const keys = require('../lib/keys.js')

const CHANNELS = ['error', 'warn', 'log', 'info', 'debug']

// capture() routes every console channel into lines until restore(). A test that assigns its own console.error keeps
// working: the assignment is kept as the inner writer, and the capture still sees each line first. Assigning back a
// function the capture handed out restores the inner writer that was there before, so nothing loops.
function capture() {
  const lines = []
  const saved = new Map()
  for (const name of CHANNELS) {
    const descriptor = Object.getOwnPropertyDescriptor(console, name)
    saved.set(name, descriptor)
    const handedOut = new WeakSet()
    const stack = [console[name]]
    Object.defineProperty(console, name, {
      configurable: true,
      get() {
        const inner = stack[stack.length - 1]
        const wrapper = (...args) => {
          lines.push(args.map(String).join(' '))
          return inner.apply(console, args)
        }
        handedOut.add(wrapper)
        return wrapper
      },
      set(fn) {
        if (handedOut.has(fn)) {
          if (stack.length > 1) stack.pop()
        } else {
          stack.push(fn)
        }
      }
    })
  }
  return {
    lines,
    restore() {
      for (const [name, descriptor] of saved) Object.defineProperty(console, name, descriptor)
    }
  }
}

// encodings(bytes) is bytes as lowercase hex, uppercase hex and base64: the forms a careless log line would use.
function encodings(bytes) {
  const lower = b4a.toString(bytes, 'hex')
  return [lower, lower.toUpperCase(), b4a.toString(bytes, 'base64')]
}

// keyForms(key) is a 9-symbol key as typed, normalized and dashed, in both cases, and its bytes in every encoding.
function keyForms(key) {
  const normalized = keys.normalize(key)
  const dashed = keys.format(normalized)
  return [
    normalized,
    normalized.toLowerCase(),
    dashed,
    dashed.toLowerCase(),
    ...encodings(b4a.from(normalized))
  ]
}

// derivedSecrets(key, appKey) are the secret keys and the LAN seed derived from a key, in every encoding.
async function derivedSecrets(key, appKey) {
  const derived = await keys.derive(key, appKey)
  return [derived.host.secretKey, derived.client.secretKey, derived.lan].flatMap((bytes) => encodings(bytes))
}

let captured = null

test('log capture: start, around the engine scenario suite', (t) => {
  captured = capture()
  t.pass('every console channel is captured')
})

require('./e2e.test.js')

test('no log line of the engine scenario suite carries a secret, a link, a forwarded name or payload bytes', async (t) => {
  const { lines } = captured
  captured.restore()

  // The values e2e.test.js uses: its application key and keys (from the key-derivation vectors), the name its VPN
  // scenario forwards, and its payloads.
  const vectors = load('key-derivation.json')
  const appKey = hex(vectors.keys[0].appKey)
  const testKey = '7KQ-M4X-9TR'
  const wrongKey = b4a.toString(hex(vectors.keys[2].normalized), 'utf8')
  const secrets = [
    ...encodings(appKey),
    ...keyForms(testKey),
    ...keyForms(wrongKey),
    ...(await derivedSecrets(testKey, appKey)),
    ...(await derivedSecrets(wrongKey, appKey))
  ]
  const forwardedNames = ['example.com']
  const payloads = ['xxxxxxxx', 'hello', 'again']
  const links = ['/k#', '/h#']

  t.ok(
    lines.some((line) => line.includes('HB-UDP-TOO-LARGE')),
    'the capture saw the HB-UDP-TOO-LARGE lines the oversized-datagram scenario logs, so it saw the engine log'
  )
  for (const [what, values] of [['secret', secrets], ['forwarded DNS name', forwardedNames], ['payload', payloads], ['link', links]]) {
    const leaks = lines.filter((line) => values.some((value) => line.includes(value)))
    // The message names how many lines leaked, never the line or the value.
    t.is(leaks.length, 0, `no captured line carries a ${what} (${lines.length} lines captured)`)
  }
})
