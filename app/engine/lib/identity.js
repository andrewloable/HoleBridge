// The host's identity (docs/designs/identity-pinning.md). A host proves, for each session, that it holds its identity
// key: it signs the session's Noise handshake hash. An app remembers the first identity it meets and refuses another
// one, so somebody who only holds the host's key cannot stand in for the host. An identity is the hex of the host's
// Ed25519 public key, or '' for none. It is no secret, but it names a host, so it is never logged.

const b4a = require('b4a')
const sodium = require('sodium-universal')

const LABEL = b4a.from('holebridge identity v1')

/**
 * checkIdentity(pinned, offered, handshakeHash) -> string
 *
 * pinned is the identity the app remembers for the host, offered the handshake's { key, proof } or undefined, and
 * handshakeHash the session's 64-byte Noise handshake hash. Returns the identity the host proved, '' for a host that
 * offers none to an app that remembers none. Throws HB-IDENTITY-CHANGED for a proof that does not hold, and when the
 * identity is not the pinned one. The error's identity field is the one the host proved, or ''.
 */
function checkIdentity(pinned, offered, handshakeHash) {
  let identity = ''
  if (offered !== undefined) {
    const signed = b4a.concat([LABEL, handshakeHash])
    if (!sodium.crypto_sign_verify_detached(offered.proof, signed, offered.key)) throw changed('')
    identity = b4a.toString(offered.key, 'hex')
  }
  if (pinned !== '' && identity !== pinned) throw changed(identity)
  return identity
}

function changed(identity) {
  const code = 'HB-IDENTITY-CHANGED'
  const reason = identity === '' ? 'the server did not prove its identity' : 'the server has another identity'
  return Object.assign(new Error(`${code}: ${reason}`), { name: 'HbError', code, reason, identity })
}

module.exports = { checkIdentity }
