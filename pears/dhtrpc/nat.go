// Ported from dht-rpc 6.27.0 index.js (_natAdd, _updateNetworkState, _checkIfFirewalled) and from
// nat-sampler 1.0.1 index.js, MIT License, Copyright (c) 2021 Mathias Buus.
//
// NAT sampling: the addresses that peers report for us, and whether our listening port is open to nodes it
// has not contacted. Every node probes that once, at start, from a second socket (probePort); a New node with
// Ephemeral false becomes persistent when the probe passes. Not ported: upstream's adaptive re-check of an
// ephemeral node, and its client socket, which stays in use while a node is firewalled: here the listening
// socket carries all traffic after the probe.
package dhtrpc

import (
	"context"
	"encoding/binary"
	"net"

	"github.com/andrewloable/HoleBridge/pears/dhtrpc/table"
)

// NATInfo is the node's address as its peers report it, and whether the node is firewalled.
type NATInfo struct {
	Host       string // the IPv4 host that peers report for us; "" until the samples name one
	Port       int    // the port that peers report; 0 when the NAT maps the port randomly
	Firewalled bool   // true until the start-up probe finds our listening port open
	Randomized bool   // the host is consistent, but the port is not
}

// NAT returns our address and firewall state, as upstream samples them from the 'to' addresses that
// peers report. A node stays ephemeral until NAT sampling shows that it is reachable.
func (n *Node) NAT() NATInfo {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.nat.info()
}

// natSampler collects the addresses that peers report for us, as the nat-sampler package does, and
// the pings that reach our listening port unasked. It is the state behind NAT.
type natSampler struct {
	listen    int             // our listening port
	host      string          // the sampled host, "" until the samples name one
	port      int             // the sampled port, 0 when the NAT maps it randomly
	size      int             // adds counted while the ring of samples is filling
	threshold int             // hits a sample needs before its address is the one we have
	top       int             // the next slot of the ring of 32 samples
	samples   []*natSample    // the ring: an address sample and a port-0 sample per add
	a, b      *natSample      // the most hit sample with a port, and the most hit with port 0
	pings     map[string]bool // hosts whose pings reached the listening port, though it had not sent to them
}

// natSample is one sampled address and how many samples matched it.
type natSample struct {
	host string
	port int
	hits int
}

// newNATSampler returns a sampler for a node that listens on port.
func newNATSampler(port int) *natSampler {
	return &natSampler{listen: port, pings: make(map[string]bool)}
}

// add records one address that a peer reported for us.
func (s *natSampler) add(host string, port int) {
	a := s.bump(host, port, 2)
	b := s.bump(host, 0, 1)
	if len(s.samples) < 32 {
		s.size++
		switch {
		case s.size < 4:
			s.threshold = s.size
		case s.size < 8:
			s.threshold = s.size - 1
		case s.size < 12:
			s.threshold = s.size - 2
		default:
			s.threshold = s.size - 3
		}
		s.samples = append(s.samples, a, b)
		s.top += 2
	} else {
		if s.top == 32 {
			s.top = 0
		}
		oa := s.samples[s.top]
		s.samples[s.top] = a
		s.top++
		oa.hits--
		ob := s.samples[s.top]
		s.samples[s.top] = b
		s.top++
		ob.hits--
	}
	if s.a == nil || s.a.hits < a.hits {
		s.a = a
	}
	if s.b == nil || s.b.hits < b.hits {
		s.b = b
	}
	switch {
	case s.a.hits >= s.threshold:
		s.host, s.port = s.a.host, s.a.port
	case s.b.hits >= s.threshold:
		s.host, s.port = s.b.host, 0
	default:
		s.host, s.port = "", 0
	}
}

// bump returns the recent sample that matches host and port, with its hits raised, or a new sample. It
// looks at four samples, spaced two slots apart, from the slot that inc names.
func (s *natSampler) bump(host string, port, inc int) *natSample {
	for i := range 4 {
		j := (s.top - inc - 2*i) & 31
		if j >= len(s.samples) {
			break
		}
		if x := s.samples[j]; x.port == port && x.host == host {
			x.hits++
			return x
		}
	}
	return &natSample{host: host, port: port, hits: 1}
}

// unsolicitedPing records a ping that reached our listening port from host without our asking for it.
func (s *natSampler) unsolicitedPing(host string) {
	s.pings[host] = true
}

// info returns our address and firewall state from the samples and pings recorded so far. A node is
// reachable when the samples name its listening port and a ping has reached that port.
func (s *natSampler) info() NATInfo {
	reachable := s.host != "" && s.port == s.listen && len(s.pings) > 0
	return NATInfo{
		Host:       s.host,
		Port:       s.port,
		Firewalled: !reachable,
		Randomized: s.host != "" && s.port == 0,
	}
}

// probePort asks the bootstrap nodes to answer a PING_NAT to our listening port, as upstream's _checkIfFirewalled does,
// and returns the sampler of the answers that arrive there, or nil when none does. The requests leave from a second
// socket, and it must run before the listening socket sends anything: a NAT or firewall lets in whatever comes from an
// address the port has sent to, so only then does an answer show that the port is open to everyone. One send per node
// is enough, since one answer is; behind a NAT the probe takes requestWait.
func (n *Node) probePort() *natSampler {
	boot := n.bootAddrs(context.Background())
	if len(boot) == 0 {
		return nil
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: n.local.IP})
	if err != nil {
		return nil
	}
	defer conn.Close()
	n.mu.Lock()
	rpc := n.rpc
	n.mu.Unlock()
	req := Request{Internal: true, Command: cmdPingNAT, Value: binary.LittleEndian.AppendUint16(nil, uint16(n.local.Port))}
	answers := make(chan *Response, len(boot))
	for _, b := range boot {
		go func() {
			resp, _ := rpc.requestFrom(context.Background(), conn, b, req, 0, nil)
			answers <- resp
		}()
	}
	for range boot {
		if resp := <-answers; resp != nil {
			probe := newNATSampler(n.local.Port)
			probe.add(resp.To.Host.String(), int(resp.To.Port))
			probe.unsolicitedPing(resp.From.IP.String())
			return probe
		}
	}
	return nil
}

// becomePersistent moves the node to the id of the address that nat names, and keeps the nodes in its
// table. From now on the id goes out with its requests and replies.
func (n *Node) becomePersistent(nat *natSampler) {
	info := nat.info()
	id := nodeID(&net.UDPAddr{IP: net.ParseIP(info.Host), Port: info.Port})
	n.mu.Lock()
	defer n.mu.Unlock()
	nodes := n.table.Closest(n.id, n.table.Len())
	n.table = table.New(id, tableK)
	for _, nd := range nodes {
		n.table.Add(nd)
	}
	n.id = id
	n.persistent = true
	n.nat = nat
}
