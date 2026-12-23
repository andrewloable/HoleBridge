package hyperdht

import (
	"context"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/pears/udx"
)

// forwarder stands in for a blind relay between two streams: it passes each datagram of one side to the other. cut
// ends it, as a client that has moved to the direct path does.
type forwarder struct {
	conn *net.UDPConn
	off  atomic.Bool
}

func newForwarder(t *testing.T, a, b *net.UDPAddr) *forwarder {
	t.Helper()
	f := &forwarder{conn: loopbackUDP(t)}
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := f.conn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			to := a
			if from.Port == a.Port {
				to = b
			}
			if !f.off.Load() {
				f.conn.WriteToUDP(buf[:n], to)
			}
		}
	}()
	return f
}

// closeFlag is the relay connection of a relayedStream under test. Closing it ends the forwarding, as a relay does when
// one side of a pairing leaves.
type closeFlag struct {
	closed atomic.Bool
	relay  *forwarder
}

func (c *closeFlag) Close() error {
	c.closed.Store(true)
	c.relay.off.Store(true)
	return nil
}

// upgradeRig is a client and a server stream that a relay carries, with the server's directUpgrade. The server learns
// of the client's move from its packets alone, since no holepunch datagram is sent.
type upgradeRig struct {
	client             *udx.Stream
	clientSock         *udx.Socket
	server             *relayedStream
	serverAddr         *net.UDPAddr
	clientAddr         *net.UDPAddr
	relay              *forwarder
	flag               *closeFlag
	up                 *directUpgrade
	moved              atomic.Int32
	clientID, serverID uint32
}

func newUpgradeRig(t *testing.T) *upgradeRig {
	t.Helper()
	cc, sc := loopbackUDP(t), loopbackUDP(t)
	r := &upgradeRig{clientID: 71, serverID: 72, flag: &closeFlag{}}
	r.clientAddr, r.serverAddr = cc.LocalAddr().(*net.UDPAddr), sc.LocalAddr().(*net.UDPAddr)
	r.relay = newForwarder(t, r.clientAddr, r.serverAddr)
	r.flag.relay = r.relay
	via := r.relay.conn.LocalAddr().(*net.UDPAddr)
	r.clientSock = newTestUDXSocket(t, cc)
	serverSock := newTestUDXSocket(t, sc)
	r.client = r.clientSock.NewStream(r.clientID)
	st := serverSock.NewStream(r.serverID)
	r.server = &relayedStream{Stream: st, relay: r.flag}
	r.up = &directUpgrade{st: st, node: serverSock, remoteID: r.clientID, moved: func() { r.moved.Add(1) }}
	st.WatchStrays(func(from *net.UDPAddr) {
		if from.Port == r.clientAddr.Port {
			r.up.heard(nil, from)
		}
	})
	if err := r.client.Connect(r.serverID, via); err != nil {
		t.Fatal(err)
	}
	if err := st.Connect(r.clientID, via); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { r.client.Close(); r.server.Close() })
	return r
}

// pass writes text on from and wants it on to within 3 s.
func pass(t *testing.T, what string, from io.Writer, to io.Reader, text string) {
	t.Helper()
	if _, err := from.Write([]byte(text)); err != nil {
		t.Fatalf("%s: write: %v", what, err)
	}
	got := make(chan string, 1)
	go func() {
		buf := make([]byte, len(text))
		if _, err := io.ReadFull(to, buf); err != nil {
			got <- err.Error()
			return
		}
		got <- string(buf)
	}()
	select {
	case s := <-got:
		if s != text {
			t.Fatalf("%s: got %q, want %q", what, s, text)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("%s: nothing within 3 s", what)
	}
}

// moveClient moves the client to the direct path and cuts the relay, as a client whose punch has landed does.
func (r *upgradeRig) moveClient(t *testing.T) {
	t.Helper()
	acked, err := r.client.ChangeRemote(r.clientSock, r.serverID, r.serverAddr)
	if err != nil {
		t.Fatal(err)
	}
	<-acked
	r.relay.off.Store(true)
}

// The relay carries the stream, then the client moves to the direct path and leaves the relay. The server follows, so
// data keeps flowing both ways, and only then lets go of the relay (HoleBridge-85m.5.33).
func TestServerFollowsClientFromRelayToDirect(t *testing.T) {
	r := newUpgradeRig(t)
	r.up.paired(r.server)
	pass(t, "client to server on the relay", r.client, r.server, "one")
	pass(t, "server to client on the relay", r.server, r.client, "two")
	if r.moved.Load() != 0 || r.flag.closed.Load() {
		t.Fatal("the server left the relay before the client moved")
	}
	r.moveClient(t)
	pass(t, "client to server on the direct path", r.client, r.server, "three")
	pass(t, "server to client on the direct path", r.server, r.client, "four")
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for !r.flag.closed.Load() {
		if ctx.Err() != nil {
			t.Fatal("the server did not let go of the relay after the move")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if n := r.moved.Load(); n != 1 {
		t.Errorf("the stream moved %d times, want 1", n)
	}
}

// A punch heard before the relay pairing is done moves the stream as soon as the pairing hands it over.
func TestServerMovesWhenPunchCameBeforePairing(t *testing.T) {
	r := newUpgradeRig(t)
	r.up.heard(nil, r.clientAddr)
	if r.moved.Load() != 0 {
		t.Fatal("the stream moved before its pairing was done")
	}
	r.up.paired(r.server)
	if r.moved.Load() != 1 {
		t.Fatal("the stream did not move once its pairing was done")
	}
	r.relay.off.Store(true)
	pass(t, "server to client on the direct path", r.server, r.client, "five")
}

// The server hears the client's punch while the client still sends through the relay, as when the punch lands right after
// the pairing. The relay must stay until the client has moved too, or the client's first packets are lost for good.
func TestRelayStaysUntilTheClientHasMoved(t *testing.T) {
	r := newUpgradeRig(t)
	r.up.paired(r.server)
	r.up.heard(nil, r.clientAddr)
	if r.moved.Load() != 1 {
		t.Fatal("the server did not move")
	}
	time.Sleep(100 * time.Millisecond)
	if r.flag.closed.Load() {
		t.Fatal("the server let go of the relay while the client was still on it")
	}
	pass(t, "client to server, client still on the relay", r.client, r.server, "seven")
	if _, err := r.client.ChangeRemote(r.clientSock, r.serverID, r.serverAddr); err != nil {
		t.Fatal(err)
	}
	pass(t, "client to server on the direct path", r.client, r.server, "eight")
	pass(t, "server to client on the direct path", r.server, r.client, "nine")
	for end := time.Now().Add(3 * time.Second); !r.flag.closed.Load(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("the server did not let go of the relay once the client had moved")
		}
	}
}

// The client is heard on one of the server's birthday sockets: the stream moves onto that socket, which outlives the
// puncher and closes with the connection.
func TestServerMovesOntoTheBirthdaySocketThatHeardTheClient(t *testing.T) {
	r := newUpgradeRig(t)
	conn := loopbackUDP(t)
	ud := newTestUDXSocket(t, conn)
	own := &dhtPunchSocket{conn: conn, ud: ud, raw: ud.Raw()}
	r.up.paired(r.server)
	r.up.heard(own, r.clientAddr)
	dhtPunchPool{}.Release(own) // the puncher is done with its sockets
	if _, err := r.client.ChangeRemote(r.clientSock, r.serverID, conn.LocalAddr().(*net.UDPAddr)); err != nil {
		t.Fatal(err)
	}
	pass(t, "client to server on the birthday socket", r.client, r.server, "ten")
	pass(t, "server to client on the birthday socket", r.server, r.client, "eleven")
	r.server.Close()
	if _, err := conn.WriteToUDP([]byte{0}, r.clientAddr); err == nil {
		t.Error("the birthday socket is still open after the connection closed")
	}
}

// A packet from an address the client did not name moves nothing.
func TestStrangerDoesNotMoveARelayedStream(t *testing.T) {
	r := newUpgradeRig(t)
	r.up.paired(r.server)
	stranger := newTestUDXSocket(t, loopbackUDP(t)).NewStream(9)
	if err := stranger.Connect(r.serverID, r.serverAddr); err != nil {
		t.Fatal(err)
	}
	if err := stranger.SendMessage([]byte("x")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if r.moved.Load() != 0 {
		t.Fatal("a stranger's packet moved the stream")
	}
	pass(t, "server to client on the relay", r.server, r.client, "six")
}
