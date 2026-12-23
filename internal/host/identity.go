package host

import (
	"crypto/ed25519"

	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// identityLabel starts the bytes the identity key signs.
const identityLabel = "holebridge identity v1"

// prove returns the host's identity proof for the session whose Noise handshake hash is hash
// (docs/designs/identity-pinning.md, Protocol). The hash differs for every session, so a recorded proof is worthless in
// another one.
func prove(identity ed25519.PrivateKey, hash [64]byte) *protocol.Identity {
	id := &protocol.Identity{}
	copy(id.Key[:], identity.Public().(ed25519.PublicKey))
	copy(id.Proof[:], ed25519.Sign(identity, append([]byte(identityLabel), hash[:]...)))
	return id
}
