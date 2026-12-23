// Writes spec/vectors/identity.json: the host identity proof of docs/designs/identity-pinning.md and the
// fingerprint, computed by sodium-universal 5.0.1. The signed bytes are the label "holebridge identity v1" and then
// the session's 64-byte Noise handshake hash.
//
// Test values only: the seeds are bytes 0x00 to 0x1f and 0xff repeated 32 times.
//
// Run: cd spec/gen && npm ci && node identity.js

'use strict'

const fs = require('fs')
const path = require('path')
const crypto = require('crypto')
const sodium = require('sodium-universal')

const LABEL = 'holebridge identity v1'
const ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ'

// The first 80 bits of the SHA-256 of the public key, as 16 Crockford symbols in groups of four.
function fingerprint(publicKey) {
  let bits = BigInt('0x' + crypto.createHash('sha256').update(publicKey).digest('hex').slice(0, 20))
  let out = ''
  for (let i = 0; i < 16; i++) {
    out = ALPHABET[Number(bits & 31n)] + out
    bits >>= 5n
  }
  return out.match(/.{4}/g).join('-')
}

const cases = [
  [Buffer.from(Array.from({ length: 32 }, (_, i) => i)), Buffer.from(Array.from({ length: 64 }, (_, i) => i))],
  [Buffer.alloc(32, 0xff), Buffer.alloc(64, 0xa5)]
].map(([seed, handshakeHash]) => {
  const publicKey = Buffer.alloc(sodium.crypto_sign_PUBLICKEYBYTES)
  const secretKey = Buffer.alloc(sodium.crypto_sign_SECRETKEYBYTES)
  sodium.crypto_sign_seed_keypair(publicKey, secretKey, seed)
  const proof = Buffer.alloc(sodium.crypto_sign_BYTES)
  sodium.crypto_sign_detached(proof, Buffer.concat([Buffer.from(LABEL), handshakeHash]), secretKey)
  return {
    seed: seed.toString('hex'),
    publicKey: publicKey.toString('hex'),
    handshakeHash: handshakeHash.toString('hex'),
    proof: proof.toString('hex'),
    fingerprint: fingerprint(publicKey)
  }
})

const file = path.join(__dirname, '..', 'vectors', 'identity.json')
fs.writeFileSync(file, JSON.stringify(cases, null, 2) + '\n')
console.log(`wrote identity.json: ${cases.length} cases`)
