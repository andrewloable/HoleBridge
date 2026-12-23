package keys

import (
	"errors"
	"testing"

	"github.com/andrewloable/HoleBridge/internal/errs"
)

// The shared vectors cover Normalize and Derive for 9 and 18 symbols (keys_test.go, derive_test.go). These are
// the cases of docs/designs/strong-keys.md they do not hold.

func TestFormatGroupsAStrongKeyInSix(t *testing.T) {
	if got, want := Format("7KQM4X9TR2WD8HPA3F"), "7KQ-M4X-9TR-2WD-8HP-A3F"; got != want {
		t.Errorf("Format = %q, want %q", got, want)
	}
}

func TestGenerateStrongIsEighteenSymbols(t *testing.T) {
	k := GenerateStrong()
	if n, err := Normalize(k); err != nil || n != k || len(k) != StrongLen {
		t.Errorf("GenerateStrong gave %d symbols, normalized unchanged %t, err %v", len(k), n == k, err)
	}
}

func TestDeriveRelayRefusesAStrongKey(t *testing.T) {
	_, err := DeriveRelay("7KQM4X9TR2WD8HPA3F", [32]byte{})
	var e *errs.Error
	if !errors.As(err, &e) || e.Code != "HB-KEY-INVALID" || e.Detail != "length" {
		t.Errorf("DeriveRelay of a strong key = %v, want HB-KEY-INVALID (length)", err)
	}
}
