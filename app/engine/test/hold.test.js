// Tests for the held-datagram buffer of one UDP port (lib/hold.js): its count cap, its byte cap, its age drop, its take and
// its clear. A fake clock (clock.at) stands in for Date.now, so the ages are exact.
const test = require('brittle')
const b4a = require('b4a')
const { HeldDatagrams } = require('../lib/hold.js')

const KIB = 1024
const FROM = { host: '127.0.0.1', family: 4, port: 40000 }

// clock returns a now() that the test moves by setting at.
function clock(at = 0) {
  const c = { at, now: () => c.at }
  return c
}

test('the defaults are 256 datagrams, 256 KiB and 10 s', (t) => {
  const held = new HeldDatagrams()
  t.is(held.maxCount, 256, 'the count cap')
  t.is(held.maxBytes, 256 * KIB, 'the byte cap')
  t.is(held.maxAgeMs, 10 * 1000, 'the age limit')
})

test('the count cap holds 256 datagrams and refuses the rest, empty ones included', (t) => {
  const held = new HeldDatagrams({ now: clock().now })
  let accepted = 0
  for (let i = 0; i < 300; i++) if (held.push(b4a.alloc(0), FROM)) accepted++
  t.is(accepted, 256, 'the first 256 empty datagrams are held')
  t.is(held.size, 256, 'and nothing more is held')
  t.is(held.push(b4a.alloc(1), FROM), false, 'a one-byte datagram is refused once the count is full')
})

test('the byte cap refuses the datagram that would pass 256 KiB, and a datagram bigger than the cap', (t) => {
  const held = new HeldDatagrams({ now: clock().now })
  t.is(held.push(b4a.alloc(200 * KIB), FROM), true, 'a 200 KiB datagram is held')
  t.is(held.push(b4a.alloc(100 * KIB), FROM), false, 'a 100 KiB one would pass the cap, so it is refused')
  t.is(held.push(b4a.alloc(56 * KIB), FROM), true, 'one that fills the cap exactly is held')
  t.is(held.size, 2, 'two datagrams are held')
  t.is(held.push(b4a.alloc(1), FROM), false, 'then even a one-byte datagram is refused')
  t.is(new HeldDatagrams({ now: clock().now }).push(b4a.alloc(256 * KIB + 1), FROM), false, 'a datagram over the cap alone is refused')
})

test('an entry older than maxAgeMs is dropped by the next push, so stale entries do not block new ones', (t) => {
  const c = clock()
  const held = new HeldDatagrams({ now: c.now })
  t.is(held.push(b4a.alloc(256 * KIB), FROM), true, 'a 256 KiB datagram fills the byte cap at time 0')
  c.at = 10000
  t.is(held.push(b4a.alloc(1), FROM), false, 'at exactly maxAgeMs it is not stale yet, so the cap still refuses')
  c.at = 10001
  t.is(held.push(b4a.alloc(1), FROM), true, 'after maxAgeMs the stale entry is dropped and the datagram is held')
  t.is(held.size, 1, 'only the new datagram is held')
})

test('stale entries stop using the count cap too', (t) => {
  const c = clock()
  const held = new HeldDatagrams({ now: c.now })
  for (let i = 0; i < 256; i++) held.push(b4a.alloc(0), FROM)
  t.is(held.push(b4a.alloc(0), FROM), false, 'the count is full at time 0')
  c.at = 10001
  t.is(held.push(b4a.alloc(0), FROM), true, 'once they are stale, a new datagram is held')
  t.is(held.size, 1, 'and the old ones are gone')
})

test('take returns the held datagrams in arrival order, as copies, and empties the list', (t) => {
  const c = clock()
  const held = new HeldDatagrams({ now: c.now })
  const first = b4a.from([1, 2, 3])
  held.push(first, FROM)
  first[0] = 9 // the sender reuses its buffer after the push
  c.at = 5000
  held.push(b4a.from([4]), { host: '10.0.0.2', family: 4, port: 5 })
  const taken = held.take()
  t.alike(taken.map((d) => [...d.payload]), [[1, 2, 3], [4]], 'in arrival order, with the bytes that were sent')
  t.alike(taken[1].from, { host: '10.0.0.2', family: 4, port: 5 }, 'each with its source')
  t.is(held.size, 0, 'the list is empty after take')
  t.is(held.push(b4a.alloc(256 * KIB), FROM), true, 'and take resets the byte count, so a full-size datagram fits again')
})

test('take leaves out the entries older than maxAgeMs', (t) => {
  const c = clock()
  const held = new HeldDatagrams({ now: c.now })
  held.push(b4a.from([1]), FROM) // at 0
  c.at = 9000
  held.push(b4a.from([2]), FROM) // at 9000
  c.at = 12000 // the first is 12000 ms old, the second 3000 ms old
  const taken = held.take()
  t.alike(taken.map((d) => [...d.payload]), [[2]], 'only the fresh datagram is returned')
  t.is(held.size, 0, 'and the list is empty after take')
})

test('clear empties the list and resets the byte count', (t) => {
  const held = new HeldDatagrams({ now: clock().now })
  held.push(b4a.alloc(256 * KIB), FROM)
  held.push(b4a.alloc(0), FROM)
  held.clear()
  t.is(held.size, 0, 'the list is empty')
  t.alike(held.take(), [], 'take returns nothing')
  t.is(held.push(b4a.alloc(256 * KIB), FROM), true, 'the byte count is reset')
})
