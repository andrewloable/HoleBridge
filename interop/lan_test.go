package interop

// The LAN route between the Go host and the app engine (docs/architecture.md, LAN route, and Limits), HoleBridge-hb5.19.4.
// The host runs with lan enabled on two free ports, the UDP discovery port and the TCP session port, picked at run time
// (lanFreePorts). Every probe and dial goes to 127.0.0.1. The find-host command of interop/engine/engine-peer.js takes the
// addresses to probe and the local addresses to sweep from the test. The connect test sends loopback-lan first, so the
// engine's own search sweeps only the loopback too. No probe in these tests leaves the loopback.
// TestLan_ResponderAnswersOnlyTheDerivedKey sends raw probes to the host's discovery port on 127.0.0.1 only, and checks that
// the host answers the probe signed with its own LAN key and stays silent to every other datagram.
// The pre-auth caps are checked from outside, with raw TCP connections that send no key.
//
// Every test here has a name that starts with TestLan_, so `CGO_ENABLED=0 go test ./interop/ -run Lan` runs them.

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/lan"
	"github.com/andrewloable/HoleBridge/internal/testvec"
)

const (
	lanLoopback   = "127.0.0.1"
	lanEchoBytes  = 1 << 20  // the echo over the LAN route: one mebibyte
	lanChunkBytes = 32 << 10 // one send: its base64 reply line must stay under the 64 KB limit of jsNode.readLines

	// lanPerIPLimit is the unauthenticated LAN connections one source address may hold: 4, per docs/architecture.md
	// (Limits, "32 in total, 4 per source IP") and internal/config defaultLimits (UnauthLANPerIP).
	lanPerIPLimit = 4

	lanStartAttempts = 3 // host starts, each on new LAN ports, before a start that takes its ports fails the test

	lanDialTimeout  = 5 * time.Second        // a dial to the host's LAN port on loopback
	lanQuietWait    = 500 * time.Millisecond // how long a held connection must stay open with nothing sent
	lanRefusedWait  = 2 * time.Second        // the fifth connection is closed at accept: well inside the 5 s handshake deadline
	lanDeadlineWait = 10 * time.Second       // the held connections are closed at the 5 s handshake deadline (Limits)
	lanLogWait      = 5 * time.Second        // the refusal is logged once the connection is closed, so the log is polled
)

const (
	lanReplyWait   = 2 * time.Second        // a probe that must be answered: a reply on loopback takes microseconds
	lanSilenceWait = 500 * time.Millisecond // a probe that must not be answered: how long the test waits for one
)

// lanPorts are the host's two LAN ports: the UDP discovery port and the TCP session port.
type lanPorts struct {
	discovery int
	tcp       int
}

// lanFreePorts returns one free UDP port and one free TCP port. The host binds them on the wildcard address
// (internal/cli/host.go startLAN), so they are picked on it too: a port free on loopback alone can be held on the LAN address.
// The host binds them a moment later, so another program could still take one in between; startLANHost then picks again.
func lanFreePorts(t *testing.T) lanPorts {
	t.Helper()
	pc, err := net.ListenPacket("udp", ":0")
	if err != nil {
		t.Fatalf("free UDP port: %v", err)
	}
	discovery := pc.LocalAddr().(*net.UDPAddr).Port
	pc.Close()
	ln, err := net.Listen("tcp", ":0")
	if err != nil {
		t.Fatalf("free TCP port: %v", err)
	}
	tcp := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	return lanPorts{discovery: discovery, tcp: tcp}
}

// lanHostJSON is the host.json of a LAN test host: the TCP echo service, and the LAN route on ports. limits, when not nil,
// is written as the host.json limits object.
func lanHostJSON(t *testing.T, hostKey string, echoPort int, ports lanPorts, limits map[string]any) string {
	t.Helper()
	doc := map[string]any{
		"key": hostKey,
		"services": map[string]any{
			"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echoPort), "kind": "tcp"},
		},
		"lan": map[string]any{"enabled": true, "discoveryPort": ports.discovery, "port": ports.tcp},
	}
	if limits != nil {
		doc["limits"] = limits
	}
	b, err := json.Marshal(doc)
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	return string(b)
}

// startLANHost starts the host of a LAN test on free LAN ports, with the echo service on echoPort, and returns the host and
// its ports. When the host reports HB-LAN-PORT-IN-USE, another program took a port between the pick and the bind, so the
// ports are picked again, up to lanStartAttempts times (the same retry startJSBootstrap makes for the JS node).
func startLANHost(t *testing.T, bootstrap []string, hostKey string, appKey [32]byte, echoPort int, limits map[string]any) (*hostProc, lanPorts) {
	t.Helper()
	for attempt := 1; ; attempt++ {
		ports := lanFreePorts(t)
		h, err := startHostProc(t, bootstrap, lanHostJSON(t, hostKey, echoPort, ports, limits), appKey)
		if err == nil {
			return h, ports
		}
		if !strings.Contains(err.Error(), "HB-LAN-PORT-IN-USE") || attempt == lanStartAttempts {
			t.Fatalf("%v", err)
		}
		t.Logf("attempt %d: a LAN port was taken before the host bound it, picking others", attempt)
	}
}

// lanConnectBlock is the lan block the app keeps for the host: the loopback address, the TCP port and the discovery port.
func lanConnectBlock(ports lanPorts) map[string]any {
	return map[string]any{
		"addresses":     []string{lanLoopback},
		"port":          ports.tcp,
		"discoveryPort": ports.discovery,
	}
}

// lanFind runs one LAN search for the host through the engine's find-host command. The last known address is the loopback
// address, and the local addresses are the loopback address alone, so the sweep covers 127.0.0.2 to 127.0.0.254 and no
// other address.
func lanFind(t *testing.T, e *enginePeer, key string, appKey [32]byte, ports lanPorts) peerLine {
	t.Helper()
	return e.call(t, map[string]any{
		"cmd":            "find-host",
		"key":            key,
		"appKey":         hex.EncodeToString(appKey[:]),
		"port":           ports.discovery,
		"lastKnown":      []string{lanLoopback},
		"localAddresses": []string{lanLoopback},
	}, harnessConnectTimeout)
}

// lanOtherHostKey returns a host key of the vectors that is not the one harnessKeys returns (spec/vectors/key-derivation.json,
// entry 2), typed the way harnessKeys types it.
func lanOtherHostKey(t *testing.T) string {
	t.Helper()
	var v struct {
		Keys []struct {
			Normalized string `json:"normalized"`
		} `json:"keys"`
	}
	testvec.Load(t, "key-derivation.json", &v)
	if len(v.Keys) < 3 {
		t.Fatalf("key-derivation.json has %d keys, want at least 3", len(v.Keys))
	}
	symbols := string(testvec.Hex(t, v.Keys[2].Normalized))
	if len(symbols) != 9 {
		t.Fatalf("the other host key has %d symbols, want 9", len(symbols))
	}
	return symbols[0:3] + "-" + symbols[3:6] + "-" + symbols[6:9]
}

// lanDial opens a TCP connection to the host's LAN port on loopback. The connection is closed when the test ends.
func lanDial(t *testing.T, tcpPort int) net.Conn {
	t.Helper()
	c, err := net.DialTimeout("tcp", net.JoinHostPort(lanLoopback, strconv.Itoa(tcpPort)), lanDialTimeout)
	if err != nil {
		t.Fatalf("dial the host's LAN port: %v", err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// lanRead waits up to wait for the host to send on c or to close it, and returns the read's error. A timeout means the
// host kept the connection open and sent nothing. Bytes from the host fail the test: none may come before the key is proven.
func lanRead(t *testing.T, c net.Conn, wait time.Duration) error {
	t.Helper()
	if err := c.SetReadDeadline(time.Now().Add(wait)); err != nil {
		t.Fatalf("set the read deadline: %v", err)
	}
	var b [1]byte
	n, err := c.Read(b[:])
	if n > 0 {
		t.Fatalf("the host sent %d byte(s) on a connection that has not proven its key", n)
	}
	return err
}

// lanTimedOut reports whether a read error is a deadline, so the host kept the connection open.
func lanTimedOut(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

// lanKeyOf returns the LAN key that hostKey and appKey derive (internal/keys, Derive). The key is a secret: it is never printed.
func lanKeyOf(t *testing.T, hostKey string, appKey [32]byte) [32]byte {
	t.Helper()
	d, err := keys.Derive(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the LAN key: %v", err)
	}
	return d.LAN.Reveal()
}

// lanNonce returns a fresh random nonce. The responder drops a nonce it has seen as a replay, so each probe gets its own.
func lanNonce(t *testing.T) [16]byte {
	t.Helper()
	var n [16]byte
	if _, err := rand.Read(n[:]); err != nil {
		t.Fatalf("random nonce: %v", err)
	}
	return n
}

// lanProbe returns the 256-byte probe signed with lanKey for nonce, stamped with the current time (lan.EncodeProbe, the codec
// of spec/vectors/lan-probe.json).
func lanProbe(lanKey [32]byte, nonce [16]byte) []byte {
	p := lan.EncodeProbe(lanKey, nonce, uint64(time.Now().UnixMilli()))
	return p[:]
}

// lanSend sends payload from a new UDP socket on 127.0.0.1 to the host's discovery port on 127.0.0.1, and waits up to wait
// for a datagram back. It returns the datagram and answered=true, or answered=false when none came in time.
func lanSend(t *testing.T, discoveryPort int, payload []byte, wait time.Duration) (reply []byte, answered bool) {
	t.Helper()
	pc, err := net.ListenPacket("udp", lanLoopback+":0")
	if err != nil {
		t.Fatalf("open a UDP socket on %s: %v", lanLoopback, err)
	}
	defer pc.Close()
	to := &net.UDPAddr{IP: net.ParseIP(lanLoopback), Port: discoveryPort}
	if _, err := pc.WriteTo(payload, to); err != nil {
		t.Fatalf("send %d bytes to the host's discovery port on %s: %v", len(payload), lanLoopback, err)
	}
	if err := pc.SetReadDeadline(time.Now().Add(wait)); err != nil {
		t.Fatalf("set the read deadline: %v", err)
	}
	buf := make([]byte, 2048)
	n, _, err := pc.ReadFrom(buf)
	if err != nil {
		if lanTimedOut(err) {
			return nil, false
		}
		t.Fatalf("read the host's reply: %v", err)
	}
	return buf[:n], true
}

// awaitLog waits until the host's stderr holds want, and fails the test when it does not within wait.
func (h *hostProc) awaitLog(t *testing.T, want string, wait time.Duration) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !strings.Contains(h.stderr.String(), want) {
		if time.Now().After(deadline) {
			t.Fatalf("the host's log has no %q within %v: stderr: %s", want, wait, h.stderr.String())
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// TestLan_FindHostNeedsTheDerivedKey: the engine's search, given the host's loopback address, finds the host with the LAN
// key derived from the host key and the application key. A host key or an application key that is not the host's derives
// another LAN key, and the engine drops a reply that does not verify under its own key, so the search finds nothing. This
// test observes only the search: the host's silence to such a probe is checked by TestLan_ResponderAnswersOnlyTheDerivedKey.
func TestLan_FindHostNeedsTheDerivedKey(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	_, ports := startLANHost(t, bootstrap, hostKey, appKey, echoPort, nil)
	engine := StartEngine(t, bootstrap)

	found := lanFind(t, engine, hostKey, appKey, ports)
	if !found.OK {
		t.Fatalf("find-host with the host's key: %s %s", found.Code, found.Detail)
	}
	if !found.Found || found.Address != lanLoopback || found.Port != ports.tcp {
		t.Fatalf("find-host with the host's key: found %v at %s port %d, want the host at %s port %d",
			found.Found, found.Address, found.Port, lanLoopback, ports.tcp)
	}

	otherApp := appKey
	for i := range otherApp {
		otherApp[i] ^= 0xff
	}
	for _, c := range []struct {
		name string
		key  string
		app  [32]byte
	}{
		{"another host key", lanOtherHostKey(t), appKey},
		{"another application key", hostKey, otherApp},
	} {
		got := lanFind(t, engine, c.key, c.app, ports)
		if !got.OK {
			t.Fatalf("find-host with %s: %s %s", c.name, got.Code, got.Detail)
		}
		if got.Found {
			t.Errorf("find-host with %s: the engine verified a reply under another key from %s port %d, want the search to find nothing",
				c.name, got.Address, got.Port)
		}
	}
}

// TestLan_ResponderAnswersOnlyTheDerivedKey: the host's LAN responder answers the probe signed with the LAN key of its own
// host key and application key, and no other datagram. Raw probes go to the host's discovery port on 127.0.0.1 only. The
// control probe gets a 64-byte reply that verifies under that key and names the host's TCP port. A probe signed with another
// host key, a probe signed with another application key, a 256-byte datagram of zeros and a 100-byte prefix of a valid probe
// get no reply within lanSilenceWait. A last control probe is answered, so the silence is not a responder that died.
func TestLan_ResponderAnswersOnlyTheDerivedKey(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	_, ports := startLANHost(t, bootstrap, hostKey, appKey, echoPort, nil)
	lanKey := lanKeyOf(t, hostKey, appKey)

	ctrlNonce := lanNonce(t)
	reply, answered := lanSend(t, ports.discovery, lanProbe(lanKey, ctrlNonce), lanReplyWait)
	if !answered {
		t.Fatalf("control probe with the host's key: no reply within %v, want one", lanReplyWait)
	}
	if len(reply) != 64 {
		t.Fatalf("control probe with the host's key: the reply is %d bytes, want 64", len(reply))
	}
	if port, ok := lan.VerifyReply(lanKey, reply, ctrlNonce); !ok || int(port) != ports.tcp {
		t.Fatalf("control probe with the host's key: the reply verifies %v with port %d, want the host's port %d",
			ok, port, ports.tcp)
	}

	otherApp := appKey
	for i := range otherApp {
		otherApp[i] ^= 0xff
	}
	silent := []struct {
		name    string
		payload []byte
	}{
		{"a probe signed with another host key", lanProbe(lanKeyOf(t, lanOtherHostKey(t), appKey), lanNonce(t))},
		{"a probe signed with another application key", lanProbe(lanKeyOf(t, hostKey, otherApp), lanNonce(t))},
		{"a 256-byte datagram of zeros", make([]byte, 256)},
		{"a 100-byte prefix of a valid probe", lanProbe(lanKey, lanNonce(t))[:100]},
	}
	for _, c := range silent {
		if reply, answered := lanSend(t, ports.discovery, c.payload, lanSilenceWait); answered {
			t.Fatalf("the host answered %s with %d bytes, want no reply", c.name, len(reply))
		}
	}

	finalNonce := lanNonce(t)
	reply, answered = lanSend(t, ports.discovery, lanProbe(lanKey, finalNonce), lanReplyWait)
	if !answered {
		t.Fatalf("control probe with the host's key after the silent probes: no reply within %v, want one", lanReplyWait)
	}
	if _, ok := lan.VerifyReply(lanKey, reply, finalNonce); !ok {
		t.Fatalf("control probe with the host's key after the silent probes: the reply does not verify")
	}
}

// TestLan_EngineConnectsOverTheLANAndEchoesOneMebibyte: the engine connects with the host's LAN block. Its search finds the
// host on the loopback address, so the route is lan. One mebibyte sent through the engine comes back intact.
func TestLan_EngineConnectsOverTheLANAndEchoesOneMebibyte(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	_, ports := startLANHost(t, bootstrap, hostKey, appKey, echoPort, nil)
	engine := StartEngine(t, bootstrap)
	// A LAN search sweeps this machine's /24s when its probe of the last known address goes unanswered. The engine then
	// reports the loopback address as its only local address, so even that sweep stays on the loopback (engine-peer.js).
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s %s", loop.Code, loop.Detail)
	}

	const host = "lan-home"
	reply := engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   host,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   lanLoopback,
		"ports":  []any{},
		"lan":    lanConnectBlock(ports),
	}, harnessConnectTimeout)
	if !reply.OK {
		t.Fatalf("connect %s with the LAN block: %s %s; events: %v", host, reply.Code, reply.Detail, engine.events)
	}
	if reply.Route != "lan" {
		t.Fatalf("connect route is %q, want lan: the search probes %s and the host answers there", reply.Route, lanLoopback)
	}
	port := servicePort(t, reply, "echo")

	open := engine.call(t, map[string]any{"cmd": "open", "port": port}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service on local port %d: %s", port, open.Detail)
	}
	payload := randomBytes(t, lanEchoBytes)
	for off := 0; off < len(payload); off += lanChunkBytes {
		end := min(off+lanChunkBytes, len(payload))
		sent := engine.call(t, map[string]any{"cmd": "send", "conn": open.Conn, "data": b64(payload[off:end])}, harnessIOTimeout)
		if !sent.OK {
			t.Fatalf("send bytes %d to %d over the LAN route: %s %s", off, end, sent.Code, sent.Detail)
		}
		if !bytes.Equal(unb64(t, sent.Data), payload[off:end]) {
			t.Fatalf("the echo of bytes %d to %d differs from what was sent", off, end)
		}
	}

	closed := engine.call(t, map[string]any{"cmd": "close-conn", "conn": open.Conn}, harnessIOTimeout)
	if !closed.OK {
		t.Fatalf("close the connection: %s", closed.Detail)
	}
	gone := engine.call(t, map[string]any{"cmd": "close", "host": host}, harnessIOTimeout)
	if !gone.OK {
		t.Fatalf("close host %s: %s %s", host, gone.Code, gone.Detail)
	}
}

// TestLan_WorksWithoutInternet: the host and the app both start while the bootstrap node's name does not resolve, as after a
// power cut with the internet down. The host keeps running, and the engine connects over the LAN and reaches the service.
func TestLan_WorksWithoutInternet(t *testing.T) {
	bootstrap := []string{"bootstrap.invalid:49737"}
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	h, ports := startLANHost(t, bootstrap, hostKey, appKey, echoPort, nil)
	h.awaitLog(t, "not on the internet yet", 40*time.Second)
	engine := StartEngine(t, bootstrap)
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s %s", loop.Code, loop.Detail)
	}
	reply := engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   "lan-home",
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   lanLoopback,
		"ports":  []any{},
		"lan":    lanConnectBlock(ports),
	}, harnessConnectTimeout)
	if !reply.OK || reply.Route != "lan" {
		t.Fatalf("connect: ok %v, route %q, %s %s, want a session over the LAN", reply.OK, reply.Route, reply.Code, reply.Detail)
	}
	open := engine.call(t, map[string]any{"cmd": "open", "port": servicePort(t, reply, "echo")}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service: %s", open.Detail)
	}
	sent := engine.call(t, map[string]any{"cmd": "send", "conn": open.Conn, "data": b64([]byte("offline"))}, harnessIOTimeout)
	if !sent.OK || string(unb64(t, sent.Data)) != "offline" {
		t.Fatalf("the echo over the LAN: ok %v, %s", sent.OK, sent.Detail)
	}
}

// TestLan_FifthUnauthenticatedConnectionFromOneAddressIsClosedAtAccept: lanPerIPLimit connections from one address that send
// no key are held open, each in its handshake. A fifth from the same address is closed at accept, at once, and the host logs
// the refusal. The held connections are closed at the 5 s handshake deadline.
func TestLan_FifthUnauthenticatedConnectionFromOneAddressIsClosedAtAccept(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	h, ports := startLANHost(t, bootstrap, hostKey, appKey, echoPort, nil)

	held := make([]net.Conn, 0, lanPerIPLimit)
	for i := 0; i < lanPerIPLimit; i++ {
		held = append(held, lanDial(t, ports.tcp))
	}
	fifth := lanDial(t, ports.tcp)
	if err := lanRead(t, fifth, lanRefusedWait); lanTimedOut(err) || err == nil {
		t.Fatalf("connection %d from %s is still open after %v (read: %v), want it closed at accept by the per-IP cap of %d",
			lanPerIPLimit+1, lanLoopback, lanRefusedWait, err, lanPerIPLimit)
	}
	h.awaitLog(t, `msg="LAN connection refused at accept" cap="per-IP cap"`, lanLogWait)

	for i, c := range held {
		if err := lanRead(t, c, lanQuietWait); !lanTimedOut(err) {
			t.Fatalf("held connection %d was closed (%v) before the handshake deadline, want it open", i+1, err)
		}
	}
	for i, c := range held {
		if err := lanRead(t, c, lanDeadlineWait); !(err != nil && !lanTimedOut(err)) {
			t.Fatalf("held connection %d is still open after %v more (read: %v), want it closed at the 5 s handshake deadline",
				i+1, lanDeadlineWait, err)
		}
	}
}
