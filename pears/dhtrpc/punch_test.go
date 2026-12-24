package dhtrpc

import (
	"context"
	"net"
	"testing"
	"time"
)

// punchLowTTL and punchDefaultTTL are the TTLs of a holepunch datagram (upstream holepuncher.js HOLEPUNCH_TTL and
// DEFAULT_TTL).
const (
	punchLowTTL     = 5
	punchDefaultTTL = 64
)

// Test case 1: a one-byte datagram that arrives on the node's socket reaches the punch handler, with the address it
// came from, and the node still answers requests afterwards. A dht-rpc packet is at least two bytes (Decode drops
// a shorter datagram), so the punch handler is the only place a one-byte datagram can go.
func TestPunchDatagramReachesPunchHandler(t *testing.T) {
	node := newNode(t, Config{})
	got := make(chan *net.UDPAddr, 4)
	stubCall(t, "OnPunch", func() { node.OnPunch(func(from *net.UDPAddr) { got <- from }) })

	sender := listen(t)
	if _, err := sender.WriteTo([]byte{0}, nodeAddr(t, node)); err != nil {
		t.Fatal(err)
	}
	select {
	case from := <-got:
		if from.Port != addrOf(sender).Port {
			t.Errorf("punch came from port %d, want the sender's port %d", from.Port, addrOf(sender).Port)
		}
	case <-time.After(punchWait):
		t.Fatal("the one-byte datagram did not reach the punch handler")
	}

	client, _ := newIO(t, noReply)
	ctx, cancel := context.WithTimeout(context.Background(), punchWait)
	defer cancel()
	resp, err := client.Request(ctx, nodeAddr(t, node), Request{Internal: true, Command: cmdFindNode, Target: make([]byte, 32)})
	checkImplemented(t, "Request", err)
	if err != nil {
		t.Fatalf("FIND_NODE after the punch got no reply: %v", err)
	}
	if resp.Error != 0 {
		t.Errorf("FIND_NODE error after the punch = %d, want 0", resp.Error)
	}
}

// SendPunchFrom sets the TTL for its one datagram and puts the socket's own TTL back.
func TestSendPunchPutsTheSocketTTLBack(t *testing.T) {
	conn, recv := listen(t), listen(t)
	if err := setIPTTL(conn, punchLowTTL); err != nil {
		t.Fatalf("setIPTTL: %v", err)
	}
	if err := SendPunchFrom(conn, addrOf(recv), punchDefaultTTL); err != nil {
		t.Fatalf("SendPunchFrom: %v", err)
	}
	recv.SetReadDeadline(time.Now().Add(punchWait))
	buf := make([]byte, 16)
	if n, _, err := recv.ReadFromUDP(buf); err != nil || n != 1 || buf[0] != 0 {
		t.Fatalf("the punch arrived as %v (%v), want one zero byte", buf[:n], err)
	}
	if ttl, err := ipTTL(conn); err != nil || ttl != punchLowTTL {
		t.Fatalf("the socket's TTL after the punch is %d (%v), want %d", ttl, err, punchLowTTL)
	}
}

// Test case 3: Observed pings a node and returns the address that node reports for the sending socket. On
// loopback that is the socket's own address: one NAT sample, which upstream's nat sampler takes from the 'to' field
// of a ping's reply.
func TestObservedIsTheAddressThePeerSees(t *testing.T) {
	tn := startTestnet(t, 3)
	node := tn.Nodes[0]
	ctx, cancel := context.WithTimeout(context.Background(), punchWait)
	defer cancel()
	var seen Addr
	var err error
	stubCall(t, "Observed", func() { seen, err = node.Observed(ctx, nodeAddr(t, tn.Nodes[1])) })
	checkImplemented(t, "Observed", err)
	if err != nil {
		t.Fatalf("Observed: %v", err)
	}
	if want := dhtAddr(nodeAddr(t, node)); seen != want {
		t.Errorf("Observed = %v:%d, want the node's own address %v:%d", seen.Host, seen.Port, want.Host, want.Port)
	}
}
