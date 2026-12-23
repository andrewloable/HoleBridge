package host

import (
	"bytes"
	"crypto/ed25519"
	"testing"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/protocol"
	"github.com/andrewloable/HoleBridge/internal/testvec"
)

// The proof and the fingerprint are those of spec/vectors/identity.json, which the app's engine checks too.
func TestIdentityVectors(t *testing.T) {
	var cases []struct{ Seed, PublicKey, HandshakeHash, Proof, Fingerprint string }
	testvec.Load(t, "identity.json", &cases)
	for _, c := range cases {
		id := prove(ed25519.NewKeyFromSeed(testvec.Hex(t, c.Seed)), [64]byte(testvec.Hex(t, c.HandshakeHash)))
		if !bytes.Equal(id.Key[:], testvec.Hex(t, c.PublicKey)) || !bytes.Equal(id.Proof[:], testvec.Hex(t, c.Proof)) {
			t.Errorf("prove = %x %x, want %s %s", id.Key, id.Proof, c.PublicKey, c.Proof)
		}
		if got := keys.Fingerprint(id.Key[:]); got != c.Fingerprint {
			t.Errorf("Fingerprint = %s, want %s", got, c.Fingerprint)
		}
	}
}

// An app that sets the identity flag gets a proof over its own session. One that does not set it, or a host without
// an identity, gets the handshake as it was.
func TestHandshakeProvesIdentity(t *testing.T) {
	identity := ed25519.NewKeyFromSeed(make([]byte, 32))
	r := newRig(t)
	r.identity = identity
	r.startHost(t, r.hostConfig(t, map[string]config.Service{}, nil), nil)
	a := r.rawConnect(t, protocol.FlagIdentity)
	id := a.handshake.Identity
	if a.handshake.Flags&protocol.FlagIdentity == 0 || id == nil {
		t.Fatalf("no identity in the host's handshake: flags %d", a.handshake.Flags)
	}
	if !bytes.Equal(id.Key[:], identity.Public().(ed25519.PublicKey)) {
		t.Error("the identity is not the host's")
	}
	hash := a.conn.HandshakeHash()
	if !ed25519.Verify(id.Key[:], append([]byte(identityLabel), hash[:]...), id.Proof[:]) {
		t.Error("the proof does not hold for this session")
	}
	b := r.rawConnect(t, 0)
	if b.handshake.Flags&protocol.FlagIdentity != 0 || b.handshake.Identity != nil {
		t.Error("an app that did not ask got an identity")
	}
}
