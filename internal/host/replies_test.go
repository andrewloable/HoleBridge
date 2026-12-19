package host

import (
	"bytes"
	"testing"

	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// Three replies offered back to back, before the drainer has run, fit a 2500-byte queue: the first is being sent
// and is not counted against the budget, and the second and third fit behind it. The fourth does not fit.
func TestReplyQueueCountsTheReplyBeingSentOutsideTheBudget(t *testing.T) {
	release := make(chan struct{})
	sent := make(chan protocol.Datagram, 8)
	q := newReplyQueue(2500, func(d protocol.Datagram) {
		sent <- d
		<-release
	})
	t.Cleanup(q.close)
	t.Cleanup(func() { close(release) }) // runs before q.close, so a blocked send can return

	payload := bytes.Repeat([]byte{'x'}, 1000)
	for flow := uint64(1); flow <= 4; flow++ {
		q.offer(flow, payload)
	}
	if d := <-sent; d.Flow != 1 {
		t.Fatalf("the first reply sent is flow %d, want flow 1", d.Flow)
	}
	q.mu.Lock()
	waiting := len(q.items)
	q.mu.Unlock()
	if waiting != 2 {
		t.Fatalf("%d replies wait behind the one being sent, want 2: the fourth does not fit 2500 bytes", waiting)
	}
}
