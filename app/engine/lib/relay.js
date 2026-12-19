// Relay key in the engine: the member key pair as the DHT default key pair, and the relayThrough policy
// that offers the relay (docs/security.md, "Relay keys"; docs/architecture.md, "Relay route").

const DHT = require('hyperdht')
const keys = require('./keys.js')

// createDht({ bootstrap, relayKey, appKey }) resolves to a HyperDHT. With a relay key, its defaultKeyPair
// is the member key pair of that relay key, so a relay admits the dial. Without one, the default key pair
// is left as HyperDHT makes it. The key is normalized first, and an invalid key rejects with HB-KEY-INVALID.
async function createDht({ bootstrap, relayKey, appKey }) {
  if (relayKey === undefined || relayKey === null) return new DHT({ bootstrap })
  // Derive before the DHT exists, so a rejected key leaves nothing running.
  const { member } = await keys.deriveRelay(relayKey, appKey)
  return new DHT({ bootstrap, keyPair: member })
}

// relayPolicy({ relayServerPublicKey, dht }) returns the relayThrough policy HyperDHT calls on a dial: it
// offers the relay when the dial is forced or the dht reports a randomized NAT, and null otherwise. The
// policy reads dht.randomized at each call, so a later dial sees the NAT as it is then. HyperDHT calls it
// with no argument, once per dial; connectDirect (lib/connect.js) calls it with true on the one retry.
function relayPolicy({ relayServerPublicKey, dht }) {
  return (force) => (force || dht.randomized ? relayServerPublicKey : null)
}

// FORCE_RELAY_CODES are the HyperDHT error codes that say a hole punch failed for a reason the relay fixes. HyperDHT
// 6.34.1 never asks the policy again after one of them, so connectDirect (lib/connect.js) dials once more with the
// relay forced. The set is the one the Hyperswarm layer retries on. Do not add PEER_NOT_FOUND, PEER_CONNECTION_FAILED,
// ETIMEDOUT or RELAY_ABORTED: a host that is simply offline would then take twice as long to report.
const FORCE_RELAY_CODES = new Set([
  'HOLEPUNCH_ABORTED',
  'HOLEPUNCH_DOUBLE_RANDOMIZED_NATS',
  'CANNOT_HOLEPUNCH',
  'REMOTE_NOT_HOLEPUNCHABLE'
])

// shouldForceRelay(err) is true when err, a HyperDHT error, has one of FORCE_RELAY_CODES. Anything else is false.
function shouldForceRelay(err) {
  return Boolean(err) && FORCE_RELAY_CODES.has(err.code)
}

module.exports = { createDht, relayPolicy, shouldForceRelay }
