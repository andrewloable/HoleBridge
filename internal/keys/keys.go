// Package keys holds the host key (9 symbols of Crockford Base32, or 18 for a strong key: docs/security.md, The key) and
// the 32-byte application key that every deployment has.
package keys

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	hexenc "encoding/hex"
	"fmt"
	"math/big"
	"strings"

	"github.com/andrewloable/HoleBridge/internal/errs"
)

// Alphabet is the Crockford Base32 alphabet a key is written in. It has no I, L, O or U.
const Alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

// Symbols in a key, and in a strong key (docs/designs/strong-keys.md).
const (
	Len       = 9
	StrongLen = 18
)

// Normalize turns user input into the canonical key of 9 or 18 symbols. It ignores case, dashes and spaces,
// reads O as 0 and I and L as 1. Only ASCII letters fold to upper case, so the dotless i and the
// long s stay characters. Length is checked before character. On failure it returns an errs.Error
// with code HB-KEY-INVALID and reason "length" or "character".
func Normalize(s string) (string, error) {
	var k []rune
	for _, r := range s {
		switch {
		case r == '-' || r == ' ':
			continue
		case 'a' <= r && r <= 'z':
			r -= 'a' - 'A'
		}
		switch r {
		case 'O':
			r = '0'
		case 'I', 'L':
			r = '1'
		}
		k = append(k, r)
	}
	if len(k) != Len && len(k) != StrongLen {
		return "", errs.E("HB-KEY-INVALID", "length", nil)
	}
	for _, r := range k {
		if !strings.ContainsRune(Alphabet, r) {
			return "", errs.E("HB-KEY-INVALID", "character", nil)
		}
	}
	return string(k), nil
}

// PINLen is the number of digits in a PIN.
const PINLen = 8

// NewPIN draws a PIN, the second secret of a key (docs/designs/pin.md): 8 digits.
func NewPIN() string {
	n, err := rand.Int(rand.Reader, big.NewInt(100_000_000))
	if err != nil {
		panic(err) // the system's random source failed: nothing safe can be drawn
	}
	return fmt.Sprintf("%0*d", PINLen, n)
}

// ValidPIN reports whether s is a PIN: 8 digits.
func ValidPIN(s string) bool {
	return len(s) == PINLen && strings.Trim(s, "0123456789") == ""
}

// Fingerprint is the short form of a host's identity that people compare: the first 80 bits of the SHA-256 of its
// public key, as 16 symbols in groups of four (docs/designs/identity-pinning.md).
func Fingerprint(publicKey []byte) string {
	sum := sha256.Sum256(publicKey)
	hi, lo := binary.BigEndian.Uint64(sum[:8]), uint64(binary.BigEndian.Uint16(sum[8:10]))
	var b strings.Builder
	for i := 0; i < 16; i++ {
		if i > 0 && i%4 == 0 {
			b.WriteByte('-')
		}
		b.WriteByte(Alphabet[hi>>59])
		hi, lo = hi<<5|lo>>11, lo<<5&0xffff // the 80 bits move left by one symbol
	}
	return b.String()
}

// Format groups a normalized key in threes: "XXX-XXX-XXX", or six groups for a strong key.
func Format(normalized string) string {
	var b strings.Builder
	for i := 0; i < len(normalized); i++ {
		if i > 0 && i%3 == 0 {
			b.WriteByte('-')
		}
		b.WriteByte(normalized[i])
	}
	return b.String()
}

// Generate returns a new random key: 9 symbols from crypto/rand, uniform over Alphabet.
func Generate() string { return generate(Len) }

// GenerateStrong returns a new random strong key, 18 symbols drawn as Generate draws them.
func GenerateStrong() string { return generate(StrongLen) }

// generate draws n symbols. Alphabet has 32 symbols and 256 is a multiple of 32, so the low five bits of a
// byte are uniform.
func generate(n int) string {
	b := make([]byte, n)
	rand.Read(b) // crypto/rand.Read never returns an error since Go 1.24.
	for i := range b {
		b[i] = Alphabet[b[i]&31]
	}
	return string(b)
}

// NewAppKey returns 32 random bytes from crypto/rand.
func NewAppKey() [32]byte {
	var k [32]byte
	rand.Read(k[:]) // crypto/rand.Read never returns an error since Go 1.24.
	return k
}

// ParseAppKey reads 64 hex digits, lowercase or uppercase. Any other input returns an errs.Error
// with code HB-APPKEY-INVALID.
func ParseAppKey(hex string) ([32]byte, error) {
	var k [32]byte
	if len(hex) != 64 {
		return k, errs.E("HB-APPKEY-INVALID", "length", nil)
	}
	if _, err := hexenc.Decode(k[:], []byte(hex)); err != nil {
		return [32]byte{}, errs.E("HB-APPKEY-INVALID", "character", nil)
	}
	return k, nil
}

// FormatAppKey writes k as 64 lowercase hex digits.
func FormatAppKey(k [32]byte) string {
	return hexenc.EncodeToString(k[:])
}
