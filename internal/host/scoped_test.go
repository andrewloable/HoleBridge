package host

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host/hosttest"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// The cases are those of docs/designs/scoped-keys.md, Tests.

// newGuest returns a scoped key for services, and the rig of an app that holds it.
func (r *rig) newGuest(t *testing.T, services ...string) (config.ScopedKey, *rig) {
	t.Helper()
	g := *r
	g.key, g.appKey = keys.Generate(), keys.NewAppKey()
	d, err := keys.Derive(g.key, g.appKey)
	if err != nil {
		t.Fatalf("Derive: %v", err)
	}
	g.hostPub, g.clientKey = [32]byte(d.Host.Public().(ed25519.PublicKey)), d.Client
	return config.ScopedKey{Key: g.key, AppKey: keys.FormatAppKey(g.appKey), Services: services}, &g
}

// writeScoped writes host.json with the rig's key, services and scoped keys, and the LAN route off.
func writeScoped(t *testing.T, dir string, r *rig, services map[string]config.Service, scoped map[string]config.ScopedKey) {
	t.Helper()
	b, err := json.Marshal(map[string]any{
		"key": keys.Format(r.key), "keys": scoped, "services": services, "lan": map[string]any{"enabled": false},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "host.json"), b, 0o600); err != nil {
		t.Fatal(err)
	}
}

// namesOf returns the service names of a list, in its order.
func namesOf(list []protocol.Service) string {
	out := ""
	for _, s := range list {
		out += s.Name + " "
	}
	return out
}

// closedWithin reports whether c's connection ends within d.
func closedWithin(c *hosttest.Client, d time.Duration) bool {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	return c.WaitClosed(ctx) == nil
}

func TestScopedKeyOpensOnlyItsServices(t *testing.T) {
	r := newRig(t)
	udp, _ := udpEcho(t)
	services := map[string]config.Service{
		"game": {Target: echoTarget(t), Kind: "tcp"},
		"nas":  {Target: echoTarget(t), Kind: "tcp"},
		"dns":  {Target: udp, Kind: "udp"},
	}
	key, guest := r.newGuest(t, "game")
	dir := t.TempDir()
	writeScoped(t, dir, r, services, map[string]config.ScopedKey{"friends": key})
	h := r.reloadHost(t, dir)

	mine, theirs := r.connect(t, r.clientKey), guest.connect(t, guest.clientKey)
	if got := namesOf(mine.Handshake().Services); got != "dns game nas " {
		t.Errorf("the host key lists %q, want every service", got)
	}
	if got := namesOf(theirs.Handshake().Services); got != "game " {
		t.Errorf("the scoped key lists %q, want game alone", got)
	}

	st, err := theirs.Open("game")
	if err != nil {
		t.Fatalf("Open of a service in the scope: %v", err)
	}
	defer st.Close()
	if got := roundTrip(t, st, []byte("hi")); string(got) != "hi" {
		t.Error("the stream of the scoped key does not echo")
	}
	// A service outside the scope must not be told apart from one that does not exist.
	_, err = theirs.Open("nas")
	outside := rejectOf(t, err)
	_, err = theirs.Open("no-such-service")
	unknown := rejectOf(t, err)
	if outside.Code != 1 || outside.Code != unknown.Code || outside.Reason != unknown.Reason {
		t.Errorf("outside the scope: code %d %q; unknown: code %d %q; want the same", outside.Code, outside.Reason, unknown.Code, unknown.Reason)
	}
	if err := theirs.Send(protocol.Flow{Flow: 1, Service: "dns", Payload: []byte("x")}); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err := theirs.Datagram(ctx); err == nil {
		t.Error("a flow outside the scope was answered")
	}

	// A reload tells the scoped key about its own services only.
	services["new"] = config.Service{Target: "127.0.0.1:9", Kind: "tcp"}
	writeScoped(t, dir, r, services, map[string]config.ScopedKey{"friends": key})
	reload(t, h)
	ctx2, cancel2 := context.WithTimeout(context.Background(), readWait)
	defer cancel2()
	if list, err := theirs.NextServices(ctx2); err != nil || namesOf(list) != "game " {
		t.Errorf("after a reload the scoped key is sent %q (%v), want game alone", namesOf(list), err)
	}
	if list, err := mine.NextServices(ctx2); err != nil || namesOf(list) != "dns game nas new " {
		t.Errorf("after a reload the host key is sent %q (%v), want every service", namesOf(list), err)
	}
	names := map[string]int{}
	for _, s := range h.Sessions() {
		names[s.Key]++
	}
	if names[config.MainKey] != 1 || names["friends"] != 1 {
		t.Errorf("sessions by key = %v, want one for main and one for friends", names)
	}
}

func TestScopedKeyRemovedOnReload(t *testing.T) {
	r := newRig(t)
	services := echoServices(t)
	key, guest := r.newGuest(t, "echo")
	dir := t.TempDir()
	writeScoped(t, dir, r, services, nil)
	h := r.reloadHost(t, dir)
	mine := r.connect(t, r.clientKey)

	// Added while the host runs.
	writeScoped(t, dir, r, services, map[string]config.ScopedKey{"friends": key})
	reload(t, h)
	theirs := guest.connect(t, guest.clientKey)
	if n := len(h.LANKeys()); n != 2 {
		t.Errorf("the LAN route serves %d keys, want 2", n)
	}

	writeScoped(t, dir, r, services, nil)
	reload(t, h)
	if !closedWithin(theirs, readWait) {
		t.Error("the session of a removed key stays open")
	}
	if closedWithin(mine, 500*time.Millisecond) {
		t.Error("the session of the host key was closed too")
	}
	if c, err := hosttest.Connect(r.tn.Nodes[1], guest.hostPub, guest.clientKey); err == nil {
		c.Close()
		t.Error("a removed key still connects")
	}
	if n := len(h.LANKeys()); n != 1 {
		t.Errorf("the LAN route serves %d keys, want 1", n)
	}
}

// The LAN route: each key is let in with its own scope, and a removed key not at all.
func TestScopedKeyOnTheLANRoute(t *testing.T) {
	r := newRig(t)
	services := echoServices(t)
	services["nas"] = config.Service{Target: "127.0.0.1:9", Kind: "tcp"}
	key, guest := r.newGuest(t, "echo")
	dir := t.TempDir()
	writeScoped(t, dir, r, services, map[string]config.ScopedKey{"friends": key})
	h := r.reloadHost(t, dir)
	r.connect(t, r.clientKey)         // the host runs
	guest.connect(t, guest.clientKey) // and has derived the scoped key

	hostSide, appSide := guest.lanPair(t, kpOf(guest.clientKey))
	serveConn(t, h, hostSide)
	c, err := hosttest.Attach(appSide)
	if err != nil {
		t.Fatalf("Attach: %v", err)
	}
	defer c.Close()
	if got := namesOf(c.Handshake().Services); got != "echo " {
		t.Errorf("on the LAN the scoped key lists %q, want echo alone", got)
	}
}
