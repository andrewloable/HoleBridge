package udx

import (
	"testing"
	"time"
)

// Packets held out of order can fill the receive window until less than one packet is free. The missing
// packet must still be taken, as in libudx (process_data_packet): dropping it stops the stream for good,
// because nothing can be delivered and so no space is ever freed (HoleBridge-85m.14).
func TestMissingPacketFitsAFullWindow(t *testing.T) {
	defer failOnPanic(t)
	_, b := pairStreams(t, linkConfig{})
	pkt := make([]byte, mss)
	n := uint32(recvWindow / mss)
	b.mu.Lock()
	for seq := uint32(1); seq <= n; seq++ {
		if seq != n/2 { // a second hole, so the window is full again after the first one is filled
			b.onData(seq, FlagData, pkt)
		}
	}
	b.onData(n+1, FlagData, pkt)
	if free := b.freeSpace(); free >= mss {
		t.Fatalf("%d bytes free, want less than one packet of %d", free, mss)
	}
	b.onData(0, FlagData, pkt)
	b.mu.Unlock()
	if _, err := readWithin(t, b, int(n/2)*mss, 5*time.Second); err != nil {
		t.Fatalf("read up to the second hole: %v", err)
	}
	b.mu.Lock()
	b.onData(n/2, FlagData, pkt)
	b.mu.Unlock()
	if _, err := readWithin(t, b, int(n+2-n/2)*mss, 5*time.Second); err != nil {
		t.Fatalf("read the rest: %v", err)
	}
}

// A peer that keeps sending in order to a reader that does not read fills the window, and at most one
// packet more.
func TestInOrderFloodStaysInTheWindow(t *testing.T) {
	defer failOnPanic(t)
	_, b := pairStreams(t, linkConfig{})
	pkt := make([]byte, mss)
	b.mu.Lock()
	defer b.mu.Unlock()
	for i := 0; i < 2*recvWindow/mss; i++ {
		b.onData(b.rcvNxt, FlagData, pkt)
	}
	if got := len(b.rbuf); got <= recvWindow-mss || got > recvWindow+mss {
		t.Fatalf("%d bytes buffered, want the window of %d and at most one packet more", got, recvWindow)
	}
}
