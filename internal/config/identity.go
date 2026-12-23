package config

import (
	"crypto/ed25519"
	"errors"
	"io/fs"

	"github.com/andrewloable/HoleBridge/internal/errs"
)

// LoadIdentity returns the host's identity key, whose seed is identity.key in dir: 64 lowercase hex digits, mode 0600.
// It makes the file on first use. The identity never changes by itself: apps remember it and refuse another one
// (docs/designs/identity-pinning.md), so a bad file is an error and is never replaced.
func LoadIdentity(dir string) (ed25519.PrivateKey, error) {
	const name = "identity.key"
	load := func() ([32]byte, error) {
		return loadHexKey(dir, name, errs.E("HB-CONFIG-INVALID", "identity.key can be read by other users: chmod 600 it", nil),
			errs.E("HB-CONFIG-INVALID", "identity.key does not hold 64 lowercase hex digits", nil))
	}
	seed, err := load()
	if errors.Is(err, fs.ErrNotExist) {
		if seed, err = createHexKey(dir, name); errors.Is(err, fs.ErrExist) {
			seed, err = load() // another command made it just now
		}
	}
	if err != nil {
		return nil, err
	}
	return ed25519.NewKeyFromSeed(seed[:]), nil
}
