package hyperdht

// The move of an accepted stream from a relay to the direct path (upstream hyperdht 6.34.1 lib/server.js onsocket and
// lib/relay-connection.js confirmDirectUpgrade). The relay can claim a stream while the hole punch still runs. When the
// punch then lands, the client moves the stream to the direct path and closes its side of the relay, so the server has
// to follow, or everything it sends is lost.

import (
	"net"
	"sync"

	"github.com/andrewloable/HoleBridge/pears/udx"
)

// directUpgrade moves one accepted stream from its relay to the client's own address, once. It needs two things, which
// come in either order: the relayed stream, and the address the client was heard from.
type directUpgrade struct {
	st       *udx.Stream
	node     *udx.Socket // the node's socket, which st is on
	remoteID uint32      // the client's stream id
	moved    func()      // called once the stream has moved

	mu    sync.Mutex
	rs    *relayedStream  // the stream as its relay pairing claimed it, nil before that
	sock  *dhtPunchSocket // the birthday socket the client was heard on, nil for the node's socket
	from  *net.UDPAddr    // where the client was heard, nil before that
	ended bool
}

// paired says that the relay pairing has claimed the stream.
func (u *directUpgrade) paired(rs *relayedStream) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.rs = rs
	u.moveLocked()
}

// heard says that a datagram of the client arrived straight from from, on the birthday socket own or, when own is nil,
// on the node's socket.
func (u *directUpgrade) heard(own *dhtPunchSocket, from *net.UDPAddr) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.sock, u.from = own, from
	u.moveLocked()
}

// moveLocked moves the stream once both parts are known. The relay stays open until neither side needs it: the client has
// acked what we sent through it, and has moved itself, with all it sent through the relay arrived. A client is often heard
// while its first packets are still on the relay. The empty message shows the client the direct path when nothing else is
// being sent (upstream confirmDirectUpgrade). The caller holds mu.
func (u *directUpgrade) moveLocked() {
	if u.ended || u.rs == nil || u.from == nil {
		return
	}
	u.ended = true
	u.st.WatchStrays(nil)
	socket := u.node
	if u.sock != nil {
		u.sock.keep()
		socket = u.sock.ud
	}
	acked, err := u.st.ChangeRemote(socket, u.remoteID, u.from)
	if err != nil { // the stream has ended
		if u.sock != nil {
			u.sock.closeSocket()
		}
		return
	}
	u.rs.own.Store(u.sock)
	peerMoved := u.st.PeerMoved()
	go func() {
		<-acked
		_ = u.st.SendMessage(nil) // a lost message is harmless: the relay stays until the client's next packet
		<-peerMoved
		u.rs.release()
	}()
	u.moved()
}
