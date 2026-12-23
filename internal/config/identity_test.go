package config

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// The identity is made on first use, 0600, and stays the same. A bad file is an error and is left as it is.
func TestLoadIdentity(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "identity.key")
	first, err := LoadIdentity(dir)
	if err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Errorf("identity.key mode = %o, want 600", info.Mode().Perm())
	}
	if again, err := LoadIdentity(dir); err != nil || !bytes.Equal(again, first) {
		t.Errorf("the second load gives another identity (err %v)", err)
	}

	if runtime.GOOS != "windows" {
		if err := os.Chmod(file, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadIdentity(dir); err == nil {
			t.Error("a file others can read was taken")
		}
	}
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte("not a key\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadIdentity(dir); err == nil {
		t.Error("a malformed file was taken")
	}
	if raw, _ := os.ReadFile(file); string(raw) != "not a key\n" {
		t.Error("a malformed file was replaced")
	}
}
