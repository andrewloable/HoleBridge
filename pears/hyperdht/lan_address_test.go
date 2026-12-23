package hyperdht

import (
	"context"
	"net"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/pears/secretstream"
)

// A server that does not know its public address names its private ones to a client it admits, and the client's first
// packet to one of them claims the stream, without a punch (upstream shareLocalAddress and connect.js' LAN shortcut).
func TestClientBehindTheSameRouterConnectsToAPrivateAddress(t *testing.T) {
	d, err := New(Config{})
	must(t, err)
	t.Cleanup(func() { d.Close() })
	lan := d.lanAddresses()
	if len(lan) == 0 {
		t.Skip("this machine has no private IPv4 address")
	}
	host := testKeyPair(3)
	srv := newServer(t, d, ServerOptions{})
	srv.mu.Lock()
	srv.keyPair, srv.listening = host, true // answer needs the key pair; no announce, since the node has no peers
	srv.mu.Unlock()
	conns := acceptAll(srv)

	conn, err := net.ListenUDP("udp4", &net.UDPAddr{})
	must(t, err)
	const clientID = 4244
	cst := newTestUDXSocket(t, conn).NewStream(clientID)
	msg, hs := firstHandshake(t, testKeyPair(5), host.Public, NoisePayload{
		Version: 1, UDX: &UDXInfo{Version: 1, ID: clientID}, SecretStream: &SecretStreamInfo{Version: 1},
	})
	reply := srv.answer(msg, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9}, false)
	if reply == nil {
		t.Fatal("the server gave no reply to an admitted handshake")
	}
	p := readReply(t, hs, reply)
	if len(p.Addresses4) == 0 || p.Addresses4[0] != lan[0] {
		t.Fatalf("the reply names %v, want the private addresses %v", p.Addresses4, lan)
	}

	must(t, cst.Connect(uint32(p.UDX.ID), udpAddrOf(p.Addresses4[0])))
	client := secretstream.Resume(cst, true, secretstream.Options{RemotePublicKey: &host.Public}, keysOf(hs))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := client.Handshake(ctx); err != nil {
		t.Fatalf("client secret stream: %v", err)
	}
	defer client.Close()
	select {
	case ac := <-conns:
		ac.Close()
	case <-ctx.Done():
		t.Fatal("the server did not accept the connection")
	}
}

// A refused client learns no address, and neither does the peer of a node on loopback.
func TestPrivateAddressesStayWithAdmittedClients(t *testing.T) {
	d, err := New(Config{})
	must(t, err)
	t.Cleanup(func() { d.Close() })
	host := testKeyPair(3)
	srv := newServer(t, d, ServerOptions{Firewall: func([32]byte, NoisePayload) bool { return true }})
	srv.mu.Lock()
	srv.keyPair, srv.listening = host, true
	srv.mu.Unlock()
	msg, hs := firstHandshake(t, testKeyPair(5), host.Public, NoisePayload{Version: 1, UDX: &UDXInfo{Version: 1, ID: 7}, SecretStream: &SecretStreamInfo{Version: 1}})
	if reply := srv.answer(msg, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9}, false); reply != nil {
		if p := readReply(t, hs, reply); len(p.Addresses4) != 0 {
			t.Errorf("the reply to a refused client names %v", p.Addresses4)
		}
	}
	if got := startTestnet(t, 1).Nodes[0].lanAddresses(); len(got) != 0 {
		t.Errorf("a node on loopback names %v", got)
	}
}
