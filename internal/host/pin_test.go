package host

import (
	"strings"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/log"
	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// The cases are those of docs/designs/pin.md, Tests, on the host's side.

const testPIN = "48151623"

// pinHost starts a host whose key has testPIN, with one tcp service, echo. It writes host.json to dir.
func pinHost(t *testing.T) (*rig, *Host, *config.Config) {
	t.Helper()
	r := newRig(t)
	cfg := r.hostConfig(t, echoServices(t), nil)
	cfg.PIN = testPIN
	h, err := New(cfg, r.appKey, Options{DHT: r.tn.Nodes[0], Log: log.New(r.logs, 0)})
	if err != nil {
		t.Fatal(err)
	}
	r.runWire(t, h)
	return r, h, cfg
}

// send writes msg and returns the host's next message.
func (a *rawApp) send(msg any) any {
	a.t.Helper()
	if err := a.write(msg); err != nil {
		a.t.Fatal(err)
	}
	return a.await("answer")
}

// ends reports whether the host ends the session within d.
func (a *rawApp) ends(d time.Duration) bool {
	select {
	case <-a.ended:
		return true
	case <-time.After(d):
		return false
	}
}

func TestPINOpensTheSession(t *testing.T) {
	r, _, _ := pinHost(t)
	a := r.rawConnect(t, protocol.FlagResume|protocol.FlagPIN)
	if a.handshake.Flags&protocol.FlagPIN == 0 || len(a.handshake.Services) != 0 {
		t.Fatalf("the handshake has flags %d and %d services, want the PIN flag and none", a.handshake.Flags, len(a.handshake.Services))
	}
	if got := a.send(protocol.PIN{PIN: "00000000"}); got != (protocol.PINRefused{}) {
		t.Errorf("a wrong PIN is answered %#v, want a refusal with no wait", got)
	}
	got, ok := a.send(protocol.PIN{PIN: testPIN}).(protocol.Services)
	if !ok || namesOf(got.Services) != "echo " {
		t.Fatalf("the right PIN is answered %#v, want the services", got)
	}
	if err := a.write(protocol.Open{Stream: 1, Service: "echo", Window: 1 << 20}); err != nil {
		t.Fatal(err)
	}
	a.awaitOpened()

	for _, digits := range []string{testPIN, "00000000"} {
		if strings.Contains(string(r.logs.Bytes()), digits) {
			t.Error("the log holds a PIN")
		}
	}
	if !strings.Contains(string(r.logs.Bytes()), "HB-PIN-WRONG") {
		t.Error("the log does not count the wrong PIN")
	}
}

func TestNothingBeforeThePIN(t *testing.T) {
	r, _, _ := pinHost(t)
	for name, msg := range map[string]any{
		"open":     protocol.Open{Stream: 1, Service: "echo", Window: 1 << 20},
		"flow":     protocol.Flow{Flow: 1, Service: "echo", Payload: []byte("x")},
		"reattach": protocol.Reattach{Stream: 1},
	} {
		a := r.rawConnect(t, protocol.FlagResume)
		if err := a.write(msg); err != nil {
			t.Fatal(err)
		}
		if !a.ends(readWait) {
			t.Errorf("%s before the PIN: the session goes on", name)
		}
	}
}

func TestPINHasATimeLimit(t *testing.T) {
	old := pinLimit
	pinLimit = 300 * time.Millisecond
	t.Cleanup(func() { pinLimit = old })
	r, _, _ := pinHost(t)
	if a := r.rawConnect(t, 0); !a.ends(readWait) {
		t.Error("a session without a PIN stays open")
	}
	a := r.rawConnect(t, 0)
	a.send(protocol.PIN{PIN: testPIN})
	if a.ends(3 * pinLimit) {
		t.Error("a session with the right PIN was ended")
	}
}

func TestPINGuessingSlowsDown(t *testing.T) {
	r := newRig(t)
	cfg := r.hostConfig(t, echoServices(t), nil)
	cfg.PIN = testPIN
	now := time.Date(2026, 1, 1, 12, 0, 0, 0, time.UTC)
	h, err := New(cfg, r.appKey, Options{DHT: r.tn.Nodes[0], Clock: func() time.Time { return now }})
	if err != nil {
		t.Fatal(err)
	}
	try := func(pin string, wantOK bool, wantWait uint64) {
		t.Helper()
		if ok, wait := h.tryPIN(h.main, pin); ok != wantOK || wait != wantWait {
			t.Errorf("tryPIN = %v, %d; want %v, %d", ok, wait, wantOK, wantWait)
		}
	}
	for range 4 {
		try("00000000", false, 0)
	}
	try(testPIN, true, 0) // the right one starts the count again
	for range 4 {
		try("", false, 0)
	}
	try("00000000", false, 60)
	try(testPIN, false, 60) // even the right one waits now
	now = now.Add(59*time.Second + time.Millisecond)
	try(testPIN, false, 1)
	now = now.Add(time.Second)
	try("00000000", false, 60) // one look a minute
	now = now.Add(time.Minute)
	try(testPIN, true, 0)
	try("00000000", false, 0)
}

// A new PIN counts from the next session on, for the host key and for a scoped key; open sessions go on.
func TestReloadChangesThePIN(t *testing.T) {
	r := newRig(t)
	services := echoServices(t)
	key, guest := r.newGuest(t, "echo")
	dir := t.TempDir()
	writeScoped(t, dir, r, services, map[string]config.ScopedKey{"guest": key})
	h := r.reloadHost(t, dir)
	mine, theirs := r.rawConnect(t, 0), guest.rawConnect(t, 0)

	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	cfg.PIN, key.PIN = "11111111", "22222222"
	cfg.Keys["guest"] = key
	if err := config.Save(dir, cfg); err != nil {
		t.Fatal(err)
	}
	reload(t, h)
	for _, c := range []struct {
		name string
		rig  *rig
		open *rawApp
		pin  string
	}{{"host key", r, mine, cfg.PIN}, {"scoped key", guest, theirs, key.PIN}} {
		if _, ok := c.open.await("services").(protocol.Services); !ok || c.open.ends(100*time.Millisecond) {
			t.Errorf("%s: the open session did not go on", c.name)
		}
		a := c.rig.rawConnect(t, 0)
		if a.handshake.Flags&protocol.FlagPIN == 0 {
			t.Fatalf("%s: a new session needs no PIN", c.name)
		}
		if _, ok := a.send(protocol.PIN{PIN: c.pin}).(protocol.Services); !ok {
			t.Errorf("%s: the new PIN is refused", c.name)
		}
	}
}
