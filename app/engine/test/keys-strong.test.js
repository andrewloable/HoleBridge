// 18-symbol strong keys (docs/designs/strong-keys.md). The shared vectors cover normalize and derive for both
// lengths in keys-normalize.test.js and keys-derive.test.js; these are the cases they do not hold.

const test = require('brittle')
const b4a = require('b4a')
const { deriveRelay, format } = require('../lib/keys')

test('format shows a strong key in six groups', (t) => {
  t.is(format('7KQM4X9TR2WD8HPA3F'), '7KQ-M4X-9TR-2WD-8HP-A3F')
})

test('a relay key has no strong form', async (t) => {
  try {
    await deriveRelay('7KQM4X9TR2WD8HPA3F', b4a.alloc(32))
    t.fail('derived')
  } catch (err) {
    t.is(err.code, 'HB-KEY-INVALID')
    t.is(err.reason, 'length')
  }
})
