package host

import (
	"sync/atomic"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host/hosttest"
	"github.com/andrewloable/HoleBridge/internal/log"
)

// The cases are those of docs/designs/expiring-keys.md, Tests. The clock is the test's; the host looks at it every few
// milliseconds here.
func TestScopedKeyExpires(t *testing.T) {
	old := expiryEvery
	expiryEvery = 20 * time.Millisecond
	t.Cleanup(func() { expiryEvery = old }) // runs last: after the host's own cleanup

	r := newRig(t)
	start := time.Date(2026, 1, 1, 12, 0, 0, 0, time.UTC)
	var ahead atomic.Int64
	key, guest := r.newGuest(t, "echo")
	key.Expires = start.Add(2 * time.Hour)
	late, tooLate := r.newGuest(t, "echo")
	late.Expires = start.Add(-time.Second)
	dir := t.TempDir()
	writeScoped(t, dir, r, echoServices(t), map[string]config.ScopedKey{"guest": key, "late": late})
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	h, err := New(cfg, r.appKey, Options{
		DHT: r.tn.Nodes[0], Dir: dir, Log: log.New(r.logs, 0),
		Clock: func() time.Time { return start.Add(time.Duration(ahead.Load())) },
	})
	if err != nil {
		t.Fatal(err)
	}
	r.runWire(t, h)

	mine, theirs := r.connect(t, r.clientKey), guest.connect(t, guest.clientKey)
	if n := len(h.LANKeys()); n != 2 {
		t.Errorf("%d keys are served, want 2: the one that had expired at start is not", n)
	}
	if c, err := hosttest.Connect(r.tn.Nodes[1], tooLate.hostPub, tooLate.clientKey); err == nil {
		c.Close()
		t.Error("a key that had expired at start connects")
	}
	if closedWithin(theirs, 300*time.Millisecond) {
		t.Fatal("the key ended before its time")
	}

	ahead.Store(int64(2 * time.Hour)) // the clock jumps, as after sleep
	if !closedWithin(theirs, readWait) {
		t.Error("a session stays open after its key expired")
	}
	if closedWithin(mine, 300*time.Millisecond) {
		t.Error("the host key's session was closed too")
	}
	if n := len(h.LANKeys()); n != 1 {
		t.Errorf("%d keys are served after the expiry, want the host key alone", n)
	}
	if c, err := hosttest.Connect(r.tn.Nodes[1], guest.hostPub, guest.clientKey); err == nil {
		c.Close()
		t.Error("an expired key still connects")
	}
	reload(t, h) // a reload does not bring it back
	if n := len(h.LANKeys()); n != 1 {
		t.Errorf("%d keys are served after a reload, want 1", n)
	}
}
