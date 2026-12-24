// Ported from hyperdht 6.34.1 lib/server.js (listen, close, the firewall and the handshake reply) and the
// createServer of index.js, MIT License, Copyright (c) 2018-2019 Mathias Buus, David Mark Clements &
// Contributors.
//
// The HyperDHT server. Listen announces the key pair on the hash of its public key, and keeps a route to
// the server on this node, so the handshakes that reach this node are answered here (router.go). The
// firewall decides each handshake once. An admitted client gets the server's reply, and a UDX stream on the
// node's socket is made for it, which the secret stream runs over. The reply also names a holepunch id and the
// relays the record is stored on. Each admitted handshake has a puncher (setupHolepuncher), except on a node under
// the relay test seam (see below). A PEER_HOLEPUNCH for its id is answered from the puncher's NAT samples
// (answerHolepunch), and the puncher punches toward the client when the client asks. Its relay policy (relay.go)
// names the relay in each reply.
//
// A node that knows its own address (remoteAddress, as upstream's dht.remoteAddress) replies OPEN and keeps no holepunch
// for the handshake, as upstream's lib/server.js does: the client connects straight to the node. The stream is claimed
// as upstream's server claims it. A handshake that came direct, or from an open client, is claimed at admission, at the
// address the client has. Any other handshake that came through a relay is claimed by the first packet from an address
// that is not the relay (claimOnFirstPacket, upstream's raw stream firewall) when the reply was open, or else only by its
// puncher, when a holepunch datagram arrives from an address the client named, or by its relay pairing, whichever lands
// first. A stream that nothing claims is given up when its handshake clears.
// The test seams take the direct claim out: dht.forceRelay lets only a relay pairing claim the stream, and
// dht.forcePunch lets only the puncher claim it. Each keeps the reply that a node without its own address gives.
// A node under dht.forceRelay alone makes no puncher, as upstream's server does with holepunch: false, so a punching
// client gets no direct path from it.
package hyperdht

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/blake2b"

	"github.com/andrewloable/HoleBridge/pears/noise"
	"github.com/andrewloable/HoleBridge/pears/secretstream"
	"github.com/andrewloable/HoleBridge/pears/udx"
)

// Command numbers of hyperdht's COMMANDS (lib/constants.js) that the server answers: the handshake, which
// the router relays, and FIND_PEER, which answers with the route's record for the hash of a key.
const (
	cmdPeerHandshake = 0
	cmdFindPeer      = 2
)

// Modes of a handshake message (lib/router.js): from the client, from the server, from the relay that
// forwards it, from the second relay, and the reply to the client.
const (
	handshakeFromClient      = 0
	handshakeFromServer      = 1
	handshakeFromRelay       = 2
	handshakeFromSecondRelay = 3
	handshakeReply           = 4
)

// Error codes of a handshake reply (lib/constants.js ERROR). The firewall state of the reply is OPEN (1) when this
// node knows its own address, and UNKNOWN (0) otherwise (admit).
const (
	handshakeNone            = 0
	handshakeAborted         = 1
	handshakeVersionMismatch = 2
)

// Timing of upstream's server: a handshake is remembered for handshakeClearWait, the record is announced
// again every announceInterval so it does not lapse, or after announceRetry when that failed, and each walk of an announce or an unannounce is
// bounded.
const (
	handshakeClearWait = 10 * time.Second
	announceInterval   = 5 * time.Minute
	announceRetry      = 10 * time.Second
	announceTimeout    = 30 * time.Second
	unannounceTimeout  = 30 * time.Second
	// headerExchangeWait is how long an admitted client has to finish the secret stream's header exchange. It is
	// upstream's HANDSHAKE_INITIAL_TIMEOUT, the time an admitted handshake gets to connect before it is dropped.
	headerExchangeWait = 10 * time.Second
	// natAnalysisWait bounds how long a probe waits for the puncher's NAT samples. The samples are pings to
	// a few nodes, so they are in long before this; upstream's analyzer waits the same way.
	natAnalysisWait = 3 * time.Second
)

// relayPingInterval is how often the server pings its relays, upstream's 3 s. A client's handshake reaches this node
// through them, and only while the router in front of this node remembers that it talks to them: many forget a UDP path
// after 30 s.
const relayPingInterval = 3 * time.Second

// serverRelays is how many nodes a server announces to, as upstream's announcer (pickBest): each is pinged all the time.
// When one stops answering, the record is announced again at once: this node is on another network, or the relay is gone.
const serverRelays = 3

// nsPeerHandshake is NS.PEER_HANDSHAKE, the Noise prologue of every handshake.
var nsPeerHandshake = dhtNamespace(cmdPeerHandshake)

var (
	errServerClosed     = errors.New("hyperdht: server closed")
	errAlreadyListening = errors.New("hyperdht: server already listening")
)

// ErrKeyPairAlreadyUsed is the error of a Listen on a key pair that another server on the same DHT listens on:
// upstream's KEYPAIR_ALREADY_USED. The first server keeps its record and its route.
var ErrKeyPairAlreadyUsed = errors.New("hyperdht: key pair already used by a server on this DHT")

// HandshakePayload is the payload a client sends inside its Noise handshake, as the NoisePayload encoding
// carries it.
type HandshakePayload = NoisePayload

// Conn is a connection: a secret stream over a UDX stream. RemotePublicKey returns the key the client proved in
// its handshake.
type Conn = secretstream.Stream

// AcceptedConn is a connection that Server.Accept returns: the Conn, and the route its stream came by.
type AcceptedConn struct {
	*Conn
	relayed bool // the stream was claimed through a relay pairing, not on the direct path or by a hole punch
}

// Relayed reports whether the connection's stream was claimed through a relay pairing, whichever side offered the
// relay, rather than on the direct path or through a hole punch. It is set before the connection is handed to Accept.
func (c *AcceptedConn) Relayed() bool {
	return c.relayed
}

// ServerOptions sets up a server. Firewall is called once for each handshake that reaches the server, with
// the key the client proved and the client's payload. It returns true to refuse the handshake. A refused
// handshake gets no reply, as upstream's firewall drops it. A nil Firewall admits every key. RelayThrough
// is the server's relay policy, as ConnectOptions has it: it is asked once per handshake, with force false,
// and returns the public key of the relay the server's connections go through, or nil for none. Both run
// off the DHT's read loop, so they may block and may use the same DHT, as a connect does. Calls for different
// handshakes may run at once, so they must be safe for concurrent use. A handshake that arrives while
// maxHandshakes others are being decided gets no reply.
// Keepalive is the interval of empty keepalive frames on each accepted connection's secret stream while it is
// idle; zero disables them. Upstream's default is 5 s (connectionKeepAlive).
// AnnounceFailed, which upstream does not have, is for a program that starts before its network is up: when it is set, a
// first announce that no node stores does not fail Listen. It is called with the error, and the server announces again
// after announceRetry until that works. Nil keeps upstream's behaviour: Listen fails.
type ServerOptions struct {
	Firewall       func(remotePublicKey [32]byte, payload HandshakePayload) bool
	RelayThrough   func(force bool) *[32]byte
	Keepalive      time.Duration
	AnnounceFailed func(err error)
}

// Server accepts the connections made to one key pair on a DHT node.
type Server struct {
	pingEvery      time.Duration // relayPingInterval; the tests shorten it before Listen
	d              *DHT
	firewall       func(remotePublicKey [32]byte, payload HandshakePayload) bool
	relayThrough   func(force bool) *[32]byte // the relay policy, asked once per handshake
	keepalive      time.Duration              // the keepalive interval of each accepted connection's secret stream
	announceFailed func(error)                // ServerOptions.AnnounceFailed
	ctx            context.Context            // canceled by Close
	cancel         context.CancelFunc         // cancels ctx

	mu            sync.Mutex
	keyPair       noise.KeyPair
	target        [32]byte
	listening     bool
	closed        bool
	handshakes    map[string][]byte         // the reply to each handshake message seen: nil when refused
	relays        []RelayInfo               // the nodes the record was stored on by the last announce
	holepunches   map[uint64]*holepunchSlot // the holepunch state of each admitted handshake, by its id
	nextHolepunch uint64
	conns         chan *AcceptedConn
}

// CreateServer returns a server on d. Nothing is announced until Listen. The server is closed by Close on d;
// on a DHT that is already closed, the server is closed from the start.
func (d *DHT) CreateServer(opts ServerOptions) *Server {
	ctx, cancel := context.WithCancel(context.Background())
	s := &Server{
		pingEvery:      relayPingInterval,
		d:              d,
		firewall:       opts.Firewall,
		relayThrough:   opts.RelayThrough,
		keepalive:      opts.Keepalive,
		announceFailed: opts.AnnounceFailed,
		ctx:            ctx,
		cancel:         cancel,
		handshakes:     make(map[string][]byte),
		holepunches:    make(map[uint64]*holepunchSlot),
		conns:          make(chan *AcceptedConn),
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		s.closed = true
		cancel()
		return s
	}
	if d.servers == nil {
		d.servers = make(map[*Server]struct{})
	}
	d.servers[s] = struct{}{}
	return s
}

// Listen starts the server on the key pair kp. It announces kp on the DHT under the hash of its public key,
// and keeps the route to this server on this node, so handshakes that reach the node are answered here. It
// returns ErrKeyPairAlreadyUsed when another server on this DHT listens on kp, and the error of the announce
// when no node stores the record, and then drops the route; with ServerOptions.AnnounceFailed it goes on instead. The record is announced again every announceInterval
// until Close.
func (s *Server) Listen(ctx context.Context, kp noise.KeyPair) error {
	s.mu.Lock()
	switch {
	case s.closed:
		s.mu.Unlock()
		return errServerClosed
	case s.listening:
		s.mu.Unlock()
		return errAlreadyListening
	}
	if !s.d.claimKey(kp.Public, s) {
		s.mu.Unlock()
		return ErrKeyPairAlreadyUsed
	}
	s.listening = true
	s.keyPair = kp
	s.target = blake2b.Sum256(kp.Public[:])
	target := s.target
	s.mu.Unlock()

	s.d.routes.set(target, route{peer: Peer{PublicKey: kp.Public[:]}, serve: s})
	err := s.announce(ctx, target, kp)
	if err != nil && (s.announceFailed == nil || ctx.Err() != nil) {
		s.d.routes.dropServer(target, s)
		s.d.releaseKey(kp.Public, s)
		s.mu.Lock()
		s.listening = false
		s.mu.Unlock()
		return err
	}
	next := announceInterval
	if err != nil {
		s.announceFailed(err)
		next = announceRetry
	}
	go s.reannounce(target, kp, next)
	return nil
}

// reannounce keeps the server reachable until Close: it pings the relays every relayPingInterval, and announces the
// record again every announceInterval, or as soon as a relay does not answer (upstream's announcer _background). A failed
// announce is tried again after announceRetry. first is how long after now the first one is due.
func (s *Server) reannounce(target [32]byte, kp noise.KeyPair, first time.Duration) {
	due := time.Now().Add(first)
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-time.After(s.pingEvery):
		}
		if s.pingRelays() && time.Now().Before(due) {
			continue
		}
		next := announceInterval
		if err := s.announce(s.ctx, target, kp); err != nil {
			next = announceRetry
		}
		due = time.Now().Add(next)
	}
}

// pingRelays pings every relay of the last announce, and reports whether all of them answered and still know this node's address. A server without
// relays has none to lose: its last announce failed, and the next one is due soon.
func (s *Server) pingRelays() bool {
	relays := s.relayList()
	var answered atomic.Int32
	var wg sync.WaitGroup
	for _, r := range relays {
		wg.Go(func() {
			// a relay that sees another address than it saw at the announce passes handshakes to the old one
			seen, err := s.d.node.Observed(s.ctx, udpAddrOf(r.RelayAddress))
			if err == nil && (Address{Host: seen.Host, Port: seen.Port}) == r.PeerAddress {
				answered.Add(1)
			}
		})
	}
	wg.Wait()
	return int(answered.Load()) >= len(relays)
}

// announce announces kp on target, within announceTimeout, and keeps the relays the record was stored on.
func (s *Server) announce(ctx context.Context, target [32]byte, kp noise.KeyPair) error {
	ctx, cancel := context.WithTimeout(ctx, announceTimeout)
	defer cancel()
	relays, err := s.d.announceRelays(ctx, target, kp, nil, serverRelays)
	s.mu.Lock()
	s.relays = relays
	s.mu.Unlock()
	return err
}

// Close unannounces the key pair, refuses the handshakes that arrive after it, and makes Accept return an
// error. The unannounce is best effort: upstream's announcer ignores its failures on stop too.
func (s *Server) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	listening, kp, target := s.listening, s.keyPair, s.target
	s.mu.Unlock()

	s.d.forgetServer(s)
	s.cancel()
	s.mu.Lock()
	punchers := make([]*holepuncher, 0, len(s.holepunches))
	for _, slot := range s.holepunches {
		if slot.p != nil {
			punchers = append(punchers, slot.p)
		}
	}
	s.mu.Unlock()
	for _, p := range punchers {
		p.destroy()
	}
	if !listening {
		return nil
	}
	s.d.releaseKey(kp.Public, s)
	s.d.routes.dropServer(target, s)
	ctx, cancel := context.WithTimeout(context.Background(), unannounceTimeout)
	defer cancel()
	_ = s.d.Unannounce(ctx, target, kp)
	return nil
}

// Accept returns the next connection whose handshake the firewall admitted, once its secret stream's header
// exchange is done. It returns an error once the server is closed.
func (s *Server) Accept() (*AcceptedConn, error) {
	select {
	case c := <-s.conns:
		return c, nil
	case <-s.ctx.Done():
		return nil, errServerClosed
	}
}

// answer returns the server's reply to msg, a client's first handshake message sent from the address from,
// or nil when the handshake gets no reply: the server is closed, the message does not verify, or the
// firewall refuses the client's key. Each message is decided once. A repeat gets the same reply, and the
// firewall is not asked again and no second stream is made, since the client resends its message until it
// hears back, and upstream keeps each handshake for a while. A repeat that arrives while the first decision
// is still running gets no reply: the client resends with the same tid, so the first decision's reply
// answers it.
func (s *Server) answer(msg []byte, from *net.UDPAddr, direct bool) []byte {
	key := string(msg)
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	if reply, seen := s.handshakes[key]; seen {
		s.mu.Unlock()
		return reply
	}
	s.handshakes[key] = nil
	kp := s.keyPair
	s.mu.Unlock()

	reply := s.admit(kp, msg, from, direct)

	s.mu.Lock()
	s.handshakes[key] = reply
	s.mu.Unlock()
	time.AfterFunc(handshakeClearWait, func() {
		s.mu.Lock()
		delete(s.handshakes, key)
		s.mu.Unlock()
	})
	return reply
}

// admit reads the client's handshake message, asks the firewall about the key the client proves, and returns
// the server's Noise reply. The reply carries the error code of the handshake, as upstream's does: a client
// with no UDX info, or a payload of another version, gets an error code and not a silence. An admitted client
// with UDX info gets a UDX stream on this node, whose id is in the reply. A stream of a handshake that came direct, or
// from an open client, is connected to the client's stream at from at once, and serve runs the secret stream over it
// after the reply is sent. Any other relayed stream is claimed later, by its puncher or its relay pairing (see the
// package comment). It returns nil when the message does not verify, the firewall refuses the client, or the stream
// cannot be made. direct says whether the handshake came straight from the client.
func (s *Server) admit(kp noise.KeyPair, msg []byte, from *net.UDPAddr, direct bool) []byte {
	hs := noise.NewResponder(kp, nsPeerHandshake[:])
	body, err := hs.Recv(msg)
	if err != nil {
		return nil
	}
	p, err := DecodeNoisePayload(body)
	if err != nil {
		return nil
	}
	_, _, _, remote := hs.Result()
	if s.firewall != nil && s.firewall(remote, p) {
		return nil
	}
	code := uint64(handshakeVersionMismatch)
	if p.Version == 1 {
		code = handshakeAborted
		if p.UDX != nil && p.UDX.ID <= math.MaxUint32 {
			code = handshakeNone
		}
	}
	offer, err := newRelayOffer(s.relayThrough, false)
	if err != nil {
		return nil
	}
	forced := s.d.forceRelay
	punched := s.d.forcePunch // only the puncher claims the stream (forcePunch)
	// advertise says whether the reply is open: this node knows its own address (remoteAddress), and no test seam
	// forces the route elsewhere. An open reply lets the client connect straight to this node, so the stream is claimed
	// by the first packet from the client (claimOnFirstPacket), and no holepunch is kept for it (upstream
	// lib/server.js, firewall ourRemoteAddr ? OPEN : UNKNOWN).
	ours := s.d.remoteAddress()
	advertise := ours != nil && !forced && !punched
	var st *udx.Stream
	var holepunch *HolepunchInfo
	var holepunchID uint64
	udxInfo := UDXInfo{Version: 1}
	cl := &streamClaim{}
	firewall := firewallUnknown
	var addresses4 []Address
	if advertise {
		firewall = firewallOpen
		addresses4 = []Address{addressOf(ours)}
	}
	// claimNow says whether the stream is claimed at admission, at the address the client has. Upstream claims at once a
	// handshake that came direct, or whose client is open (firewall OPEN), and no other: a relayed handshake waits for its
	// puncher or its relay pairing. A forced or punched stream never claims at admission.
	claimNow := false
	// fail returns no reply, and drops the stream made for this handshake.
	fail := func() []byte {
		if st != nil {
			st.Destroy()
		}
		return nil
	}
	if code == handshakeNone {
		st = s.d.newStream()
		if forced && offer == nil && p.RelayThrough == nil {
			return fail() // a forced stream is claimed only through a relay, and this handshake names none
		}
		claimNow = !forced && !punched && (direct || p.Firewall == firewallOpen)
		if claimNow {
			if err := st.Connect(uint32(p.UDX.ID), from); err != nil {
				return fail()
			}
			cl.take()
		}
		udxInfo.ID = uint64(st.ID())
		if !advertise {
			holepunchID = s.reserveHolepunch()
			holepunch = &HolepunchInfo{ID: holepunchID, Relays: s.relayList()}
		}
		if !forced && !punched {
			addresses4 = append(addresses4, s.d.lanAddresses()...)
		}
	}
	payload, err := EncodeNoisePayload(NoisePayload{
		Error:        code,
		Firewall:     firewall,
		Addresses4:   addresses4,
		Holepunch:    holepunch,
		UDX:          &udxInfo,
		SecretStream: &SecretStreamInfo{Version: 1},
		RelayThrough: offer.info(),
	})
	if err != nil {
		return fail()
	}
	out, err := hs.Send(payload)
	if err != nil {
		return fail()
	}
	if st != nil {
		var up *directUpgrade
		_, _, hash, _ := hs.Result()
		keys := keysOf(hs)
		if advertise {
			st.SetFirewall(s.claimOnFirstPacket(st, cl, uint32(p.UDX.ID), keys))
			if !claimNow {
				giveUpUnclaimed(st, cl)
			}
		} else {
			slot := s.keepHolepunchWith(holepunchID, punchSecret(hash), offer != nil, st, cl)
			// A forced server (the relay test seam) runs no hole-punch responder, as upstream's server does with the option
			// holepunch: false: a probe finds no puncher and is aborted, and the stream is claimed only by its relay pairing.
			if !forced || punched {
				s.setupHolepuncher(slot, &p, st, keys, cl)
				up = slot.up
			}
			if punched {
				return out
			}
		}
		if claimNow {
			go s.serve(st, keys, false)
			return out
		}
		// A relayed stream waits for its puncher, or for its relay pairing, whichever claims it first (upstream's
		// _relayConnection). The pairing runs where the reply names a relay: this side's own as initiator, else the one the
		// client offered as responder.
		switch {
		case offer != nil:
			go s.serveRelayed(st, cl, *offer, true, keys, up)
		case p.RelayThrough != nil:
			go s.serveRelayed(st, cl, offerOf(p.RelayThrough), false, keys, up)
		}
	}
	return out
}

// claimOnFirstPacket returns the firewall of the stream st of an open reply, as upstream's raw stream firewall does
// (lib/server.js): the first packet that arrives on st from an address claims the stream, and st connects to that
// address, with the client's stream id remoteID, so the secret stream runs over it (keys). The claim is exclusive with
// the puncher and the relay pairing through cl, and a packet from a port outside 1..65535 claims nothing. A test seam
// (forceRelay, forcePunch) claims nothing here, since its one route must stand.
func (s *Server) claimOnFirstPacket(st *udx.Stream, cl *streamClaim, remoteID uint32, keys secretstream.Keys) func(from *net.UDPAddr) bool {
	return func(from *net.UDPAddr) bool {
		if from == nil || from.Port < 1 || from.Port > 65535 || s.d.forceRelay || s.d.forcePunch {
			return false
		}
		if !cl.take() {
			return false
		}
		peer := &net.UDPAddr{IP: append(net.IP(nil), from.IP...), Port: from.Port, Zone: from.Zone}
		if err := st.Connect(remoteID, peer); err != nil {
			return false
		}
		go s.serve(st, keys, false)
		return true
	}
}

// giveUpUnclaimed gives st up when its handshake clears, if nothing has claimed it by then. A handshake that never
// connects holds no stream (upstream's handshake clear destroys a stream that no path took).
func giveUpUnclaimed(st *udx.Stream, cl *streamClaim) {
	time.AfterFunc(handshakeClearWait, func() {
		if cl.take() {
			st.Destroy()
		}
	})
}

// reserveHolepunch returns a new holepunch id. The id goes in the reply, and the payload of the handshake is kept
// under it once the handshake is complete (keepHolepunch).
func (s *Server) reserveHolepunch() uint64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := s.nextHolepunch
	s.nextHolepunch++
	return id
}

// holepunchSlot is the holepunch state of one admitted handshake: the coder of its probes, its puncher, the round
// of the last probe that updated the puncher, and the channel closed when the puncher's NAT samples are in.
type holepunchSlot struct {
	sp         *securePayload
	round      uint64
	p          *holepuncher
	sampled    chan struct{}
	up         *directUpgrade // moves the stream off its relay once the punch lands; nil without a puncher
	relayToken bool           // the handshake's reply offered a relay: a punch that must wait is answered with TRY_LATER, not an abort
}

// keepHolepunch keeps the holepunch slot of an admitted handshake under id, for handshakeClearWait, as upstream
// keeps a handshake's holepunch slot. Its puncher is stopped when the slot goes.
func (s *Server) keepHolepunch(id uint64, secret [32]byte) *holepunchSlot {
	return s.keepHolepunchWith(id, secret, false, nil, nil)
}

// keepHolepunchWith is keepHolepunch for a handshake whose reply offered a relay (relayToken), with the stream st its
// claim cl guards. The flag is set before the slot is published, so no probe reads it unset. When the slot goes, a
// stream that nothing has claimed is given up, so a handshake that never connects holds no stream (upstream's
// handshake clear destroys a relayed stream that no puncher or relay took). Taking the claim here also keeps a path
// that is still pending from claiming a stream that is given up.
func (s *Server) keepHolepunchWith(id uint64, secret [32]byte, relayToken bool, st *udx.Stream, cl *streamClaim) *holepunchSlot {
	slot := &holepunchSlot{sp: newSecurePayload(secret), relayToken: relayToken}
	s.mu.Lock()
	s.holepunches[id] = slot
	s.mu.Unlock()
	time.AfterFunc(handshakeClearWait, func() {
		s.mu.Lock()
		if s.holepunches[id] == slot {
			delete(s.holepunches, id)
		}
		p := slot.p
		s.mu.Unlock()
		if p != nil {
			p.destroy()
		}
		if st != nil && cl != nil && cl.take() {
			st.Destroy()
		}
	})
	return slot
}

// setupHolepuncher makes the puncher of an admitted handshake, as upstream's setupHolepuncher does. The puncher
// answers the client's probes and punches toward the addresses the client names. Its NAT samples are pings to a
// few nodes, taken in the background; answerHolepunch waits for them. The puncher also claims the stream (upstream's
// onsocket on the puncher's onconnect): a holepunch datagram from an address the client named connects the stream to
// that address, on the socket it arrived on, and the secret stream runs over it. The first UDX packet of the stream
// from such an address does the same (upstream's raw stream firewall): the client's holepunch datagram is lost when it
// arrives before ours has opened our NAT, and a client that has heard us sends stream packets only. It is not called for a forced server
// (dht.forceRelay without dht.forcePunch): that server runs no puncher, so the stream is claimed only by its relay.
func (s *Server) setupHolepuncher(slot *holepunchSlot, p *NoisePayload, st *udx.Stream, keys secretstream.Keys, cl *streamClaim) {
	cfg := punchConfig{Pool: s.d.punchPool(), RemoteFirewall: p.Firewall, Gate: s.d.gate(), Sample: s.d.sampleSocket}
	var claimed atomic.Bool // the puncher has claimed the stream
	up := &directUpgrade{st: st, node: s.d.node.Socket(), remoteID: uint32(p.UDX.ID), moved: func() {
		s.mu.Lock()
		hp := slot.p
		s.mu.Unlock()
		hp.destroy()
	}}
	slot.up = up
	cfg.OnPunchFrom = func(sock punchSocket, from *net.UDPAddr) {
		if !cl.take() {
			up.heard(birthdayOf(sock), from) // a relay carries the stream: follow the client to the direct path
			return
		}
		claimed.Store(true)
		conn, err := punchedConn(st, birthdayOf(sock), uint32(p.UDX.ID), from)
		if err != nil {
			st.Destroy()
			return
		}
		s.mu.Lock()
		hp := slot.p
		s.mu.Unlock()
		if hp != nil {
			hp.destroy() // the stream runs on its socket now: the node's handle or a kept birthday socket
		}
		go s.serve(conn, keys, false)
	}
	hp := newHolepuncher(cfg)
	sampled := make(chan struct{})
	s.mu.Lock()
	slot.p = hp
	slot.sampled = sampled
	s.mu.Unlock()
	relayed := slot.relayToken || p.RelayThrough != nil
	hp.meetLocal(p.Addresses4...)
	node := s.d.punchSocket()
	st.SetFirewall(func(from *net.UDPAddr) bool {
		if from == nil || from.Port < 1 || from.Port > 65535 {
			return false
		}
		if !relayed {
			// A client behind the same router can reach a private address of ours (lanAddresses) without a punch. It may come
			// from an address it did not name, through a router of its own. Upstream lets any address in here.
			hp.meetLocal(addressOf(from))
		}
		hp.onPunchMessage(node, from)
		// a relay's packets can arrive just before its pairing connects the stream, so they are let through
		return claimed.Load() || relayed
	})
	// Our punch can reach the client when its own is lost. It then moves the stream, and its packets are the only sign.
	st.WatchStrays(func(from *net.UDPAddr) {
		if hp.names(from) {
			up.heard(nil, from)
		}
	})
	go func() {
		defer close(sampled)
		s.d.sampleNATFromPings(s.ctx, hp, s.d.observers())
	}()
}

// observeProbe takes a NAT sample for the puncher of handshake id from a relayed probe: seen is the address the relay
// gives the server (the probe's to), and from is the relay that forwarded the probe (upstream _onpeerholepunch,
// p.nat.add(req.to, req.from)). It does nothing for an unknown id. Upstream takes the sample only when the probe came in
// on the puncher's own socket, so once the puncher has reopened onto a birthday socket the relayed probe is no sample of
// that socket; a probe comes in on the node's socket.
func (s *Server) observeProbe(id uint64, seen, from Address) {
	s.mu.Lock()
	slot := s.holepunches[id]
	s.mu.Unlock()
	if slot == nil || slot.p == nil {
		return
	}
	if sock := slot.p.probeSocket(); sock == nil || birthdayOf(sock) != nil {
		return
	}
	slot.p.observe(seen, from)
}

// answerHolepunch returns the server's encrypted reply to a holepunch probe for the handshake id. The probe's
// payload came from the client at peer, through the relay at from. It returns nil when no admitted handshake has
// id, or the payload does not decrypt. A probe for a handshake with a live puncher is answered from the puncher
// (answerWithPuncher). Without a puncher, a probe that reports an error or asks to punch gets an abort, and any
// other probe gets an answer with the token of the client's address when a relay of the record forwarded it.
func (s *Server) answerHolepunch(id uint64, payload []byte, peer, from *net.UDPAddr) []byte {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	slot, ok := s.holepunches[id]
	fromRelay := s.isRelayLocked(from)
	var p *holepuncher
	var sampled chan struct{}
	if ok {
		p, sampled = slot.p, slot.sampled
	}
	s.mu.Unlock()
	if !ok {
		return nil
	}
	remote, ok := slot.sp.decrypt(payload)
	if !ok {
		return nil
	}
	if p != nil && !p.destroyed() {
		return s.answerWithPuncher(slot, p, sampled, remote, peer, fromRelay)
	}
	reply := HolepunchPayload{Firewall: firewallUnknown, Round: remote.Round, RemoteToken: remote.Token}
	switch {
	case remote.Error != 0 || remote.Punching:
		reply = HolepunchPayload{Error: handshakeAborted, Firewall: firewallUnknown, Round: remote.Round}
	case fromRelay:
		token := slot.sp.token(addressOf(peer))
		reply.Token = token[:]
	}
	out, err := slot.sp.encrypt(reply)
	if err != nil {
		return nil
	}
	return out
}

// answerWithPuncher answers a probe for a handshake whose puncher p is live, as upstream's _onpeerholepunch does.
// The probe's firewall, addresses and punching state update the puncher, and a probe that asks to punch starts the
// punch once the NAT samples are in. The reply carries the puncher's own NAT state, and the client's token echoed
// back when a relay forwarded the probe. An error, or a punch the puncher cannot start, aborts the handshake's
// punch.
func (s *Server) answerWithPuncher(slot *holepunchSlot, p *holepuncher, sampled chan struct{}, remote HolepunchPayload, peer *net.UDPAddr, fromRelay bool) []byte {
	if remote.Error != 0 {
		return s.abortPunch(slot, p, remote.Round)
	}
	token := slot.sp.token(addressOf(peer))
	echoed := fromRelay && bytes.Equal(remote.RemoteToken, token[:])
	s.mu.Lock()
	update := remote.Round >= slot.round
	if update {
		slot.round = remote.Round
	}
	s.mu.Unlock()
	if update {
		var echo netip.Addr
		if echoed {
			echo = addressOf(peer).Host
		}
		p.updateRemote(remote.Firewall, remote.Punching, remote.Addresses, echo)
	}
	if sampled != nil {
		select {
		case <-sampled:
		case <-time.After(natAnalysisWait):
		case <-s.ctx.Done():
			return nil
		}
	}
	// An unstable NAT is reopened on a fresh socket, unless the client is punching already (upstream _onpeerholepunch:
	// analyze(false), then analyze(true) when the client is not punching). A socket that stays unstable aborts the punch.
	stable, _ := p.analyze(s.ctx, false)
	if _, _, remotePunching := p.firewalls(); !remotePunching && !stable {
		var err error
		stable, err = p.analyze(s.ctx, true)
		if p.destroyed() {
			return nil
		}
		if err != nil || !stable {
			return s.abortPunch(slot, p, remote.Round)
		}
	}
	// Fast open: a consistent NAT whose address the client names as its session target punches back at once, so the
	// client's punch is not the first datagram on the path (upstream _onpeerholepunch, fast mode).
	if coerceFirewall(p.natFirewall()) == firewallConsistent && remote.RemoteAddress != nil && namesAddress(p.natAddresses(), *remote.RemoteAddress) {
		p.punchBack(addressOf(peer))
	}
	if remote.Punching {
		if remoteF, localF, _ := p.firewalls(); (remoteF >= firewallRandom || localF >= firewallRandom) && !p.gate.ready(time.Now()) {
			return s.tryLater(slot, p, remote, peer, fromRelay)
		}
		punching, err := p.punch()
		if p.destroyed() {
			return nil
		}
		if errors.Is(err, errPunchGated) {
			return s.tryLater(slot, p, remote, peer, fromRelay)
		}
		if err != nil || !punching {
			return s.abortPunch(slot, p, remote.Round)
		}
	}
	reply := HolepunchPayload{
		Firewall:    p.natFirewall(),
		Round:       remote.Round,
		Connected:   p.connected(),
		Punching:    p.isPunching(),
		Addresses:   p.natAddresses(),
		RemoteToken: remote.Token,
	}
	if fromRelay {
		reply.Token = token[:]
	}
	out, err := slot.sp.encrypt(reply)
	if err != nil {
		return nil
	}
	return out
}

// abortPunch stops the puncher of a handshake and returns the abort reply to its probe (upstream _abort).
func (s *Server) abortPunch(slot *holepunchSlot, p *holepuncher, round uint64) []byte {
	return s.abortPunchWith(slot, p, round, handshakeAborted)
}

// tryLater answers a punching probe with TRY_LATER while randomized punches run (upstream _onpeerholepunch). A handshake
// with a relay keeps its puncher, and the answer echoes the client's token when a relay forwarded the probe. Without a
// relay the handshake is aborted with that error.
func (s *Server) tryLater(slot *holepunchSlot, p *holepuncher, remote HolepunchPayload, peer *net.UDPAddr, fromRelay bool) []byte {
	if !slot.relayToken {
		return s.abortPunchWith(slot, p, remote.Round, holepunchTryLater)
	}
	token := slot.sp.token(addressOf(peer))
	reply := HolepunchPayload{
		Error:       holepunchTryLater,
		Firewall:    p.natFirewall(),
		Round:       remote.Round,
		Connected:   p.connected(),
		Punching:    p.isPunching(),
		Addresses:   p.natAddresses(),
		RemoteToken: remote.Token,
	}
	if fromRelay {
		reply.Token = token[:]
	}
	out, err := slot.sp.encrypt(reply)
	if err != nil {
		return nil
	}
	return out
}

// namesAddress reports whether a is one of addrs, by host and port.
func namesAddress(addrs []Address, a Address) bool {
	for _, x := range addrs {
		if x.Host == a.Host && x.Port == a.Port {
			return true
		}
	}
	return false
}

// abortPunchWith is abortPunch with the error code of the reply: handshakeAborted, or holepunchTryLater when a
// handshake without a relay cannot wait (upstream _abort(h, ERROR.TRY_LATER)).
func (s *Server) abortPunchWith(slot *holepunchSlot, p *holepuncher, round uint64, code uint64) []byte {
	p.destroy()
	out, err := slot.sp.encrypt(HolepunchPayload{Error: code, Firewall: firewallUnknown, Round: round})
	if err != nil {
		return nil
	}
	return out
}

// relayList returns a copy of the relays the record was stored on by the last announce.
func (s *Server) relayList() []RelayInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]RelayInfo(nil), s.relays...)
}

// isRelayLocked reports whether addr is one of the relays the record was stored on. The caller holds mu.
func (s *Server) isRelayLocked(addr *net.UDPAddr) bool {
	if addr == nil || addr.IP.To4() == nil {
		return false
	}
	a := addressOf(addr)
	for _, r := range s.relays {
		if r.RelayAddress == a {
			return true
		}
	}
	return false
}

// serveRelayed claims st through a relay pairing (pairRelay) on the relay offer r, as initiator or responder, and
// serves the claimed stream once the pairing lands. A pairing that fails before it takes the claim, or that loses the
// claim to the puncher or the direct path, serves nothing and leaves st alone: st is given up when its handshake clears,
// unless a path claims it first. A pairing that took the claim and then failed (errClaimHeld) holds st, and no other path
// can serve it now, so st is ended here at once. Upstream also ends a stream whose relay failed (maybeDestroyRelayHandshake
// in lib/server.js), but only after its relay recovery wait when a puncher is still there.
func (s *Server) serveRelayed(st *udx.Stream, cl *streamClaim, r relayOffer, initiator bool, keys secretstream.Keys, up *directUpgrade) {
	rs, _, err := s.d.pairRelay(s.ctx, cl, st, r, initiator)
	if errors.Is(err, errClaimHeld) {
		st.Destroy()
		return
	}
	if err != nil {
		return
	}
	// pairRelay returns only once it has taken the stream's claim, so this stream is the one that won it.
	if r, ok := rs.(*relayedStream); ok && up != nil {
		up.paired(r)
	}
	s.serve(rs, keys, true)
}

// serve runs the secret stream over conn, the stream of an admitted handshake, and hands the connection to Accept
// once the header exchange is done. relayed says whether conn was claimed through a relay pairing, and is set on the
// connection before it is handed over. The exchange has headerExchangeWait. A client that does not finish it in time
// has its stream closed, since Handshake closes the stream when its context ends, and so does a server that closes
// first.
func (s *Server) serve(conn io.ReadWriteCloser, keys secretstream.Keys, relayed bool) {
	ctx, cancel := context.WithTimeout(s.ctx, headerExchangeWait)
	defer cancel()
	c := secretstream.Resume(conn, false, secretstream.Options{Keepalive: s.keepalive}, keys)
	if err := c.Handshake(ctx); err != nil {
		return // Handshake has closed the stream
	}
	ac := &AcceptedConn{Conn: c, relayed: relayed}
	select {
	case s.conns <- ac:
	case <-s.ctx.Done():
		c.Close()
	}
}
