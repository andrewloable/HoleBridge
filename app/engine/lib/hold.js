// HeldDatagrams is the buffer of datagrams that wait for a session on one UDP port (lib/engine.js). A datagram that
// arrives while its host has no session waits for the next one. UDP is lossy, so an old datagram is dropped rather
// than sent late, and a full buffer refuses new ones: the peers that send them are not trusted (a port bound to
// 0.0.0.0 takes datagrams from the LAN), so both caps bound what they can make the engine keep.
//
// A datagram costs max(length, 1) bytes, so an empty datagram still counts toward the count cap.

const b4a = require('b4a')

class HeldDatagrams {
  constructor({ maxBytes = 256 * 1024, maxCount = 256, maxAgeMs = 10 * 1000, now = Date.now } = {}) {
    this.maxBytes = maxBytes
    this.maxCount = maxCount
    this.maxAgeMs = maxAgeMs
    this.now = now
    this.items = [] // { payload, from, at, cost } in arrival order
    this.bytes = 0 // the sum of the costs of the items
  }

  get size() {
    return this.items.length
  }

  // expire drops the entries at the front that are older than maxAgeMs at time at. The front is the oldest.
  expire(at) {
    while (this.items.length > 0 && at - this.items[0].at > this.maxAgeMs) {
      this.bytes -= this.items.shift().cost
    }
  }

  // push holds a copy of payload from from, and returns true. It returns false and holds nothing when the datagram
  // would pass maxCount entries or maxBytes bytes. Stale entries are dropped first, so they never block a new one.
  push(payload, from) {
    const at = this.now()
    this.expire(at)
    const cost = Math.max(payload.length, 1)
    if (this.items.length + 1 > this.maxCount || this.bytes + cost > this.maxBytes) return false
    this.items.push({
      payload: b4a.from(payload),
      from: { host: from.host, family: from.family, port: from.port },
      at,
      cost
    })
    this.bytes += cost
    return true
  }

  // take returns the held datagrams in arrival order, as { payload, from }, leaving out the stale ones, and empties
  // the list.
  take() {
    const at = this.now()
    const fresh = this.items.filter((item) => at - item.at <= this.maxAgeMs)
    this.clear()
    return fresh.map(({ payload, from }) => ({ payload, from }))
  }

  clear() {
    this.items = []
    this.bytes = 0
  }
}

module.exports = { HeldDatagrams }
