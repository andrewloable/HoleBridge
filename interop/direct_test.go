// Direct route interop (HoleBridge-hb5.19.3): the Go host and the app engine agree on the direct route. The holebridge
// binary runs as a child process on the JS testnet (StartHost), and the app engine modules run under bare as
// interop/engine/engine-peer.js (StartEngine). The engine connects by the host key and the application key, as the app
// does, and the tests check what comes back. Two tests run the host in this process instead: the version mismatch test,
// with the version seam host.AnnounceVersionForTest, and the reject codes test, with host.Options.Dial standing for the
// targets, so codes 3 and 4 do not depend on how the machine's network answers a connect.
//
// Two limits of the engine peer, which the tests work around and do not hide. A stream opens through a local TCP
// listener only for a service the host listed at connect, and through the VPN front (vpn-start) only for a service it
// listed too (lib/engine.js planVpn refuses any other name). So a stream to a service the host does not know cannot be
// made here. Reject code 1 is reached through a udp service: the host answers a stream to one with code 1 ("use a flow").
// The app's reject reason for code 1 is the engine's fixed text, "unknown service".
package interop

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host"
)

const (
	directHost    = "home"      // the name the engine gives the host
	directWeb     = "web"       // a tcp service: the echo server
	directRefused = "refused"   // a tcp service whose target port is closed: code 3
	directSlow    = "slow"      // a tcp service whose target does not answer: code 4
	directFlows   = "flow-only" // a udp service: a stream to it is code 1 at the host

	directBlackhole = "192.0.2.1:9"    // TEST-NET-1 (RFC 5737): nothing answers there, so the connect times out
	directConnectTO = "2s"             // the host's target connect timeout (host.json, limits.targetConnectTimeout)
	directVPNAddr   = "198.18.0.2"     // a service address of the VPN range (spec/ipc.md, point 7)
	directEventWait = 30 * time.Second // a reject or the VPN port: the host answers within its connect timeout

	directEchoBytes  = 10 << 20 // the large echo
	directChunkBytes = 32 << 10 // one send or read: its base64 reply line must stay under the 64 KB limit of jsNode.readLines
	directStreams    = 20       // streams open at once in the slow-reader test
	directSmallBytes = 16 << 10 // what each of the other streams echoes in that test
	// directSlowBytes is what the slow reader's stream carries: more than the stream's 2 MiB window plus any socket
	// buffering in front of the paused socket, so the stream must stall.
	directSlowBytes = 16 << 20

	socksGeneralFailure = 0x01 // RFC 1928 REP, the reply the VPN front gives a failed open that has no reject mapping
)

// directFixture is the host of a direct test: its keys, the echo servers and the closed port its refused service targets.
type directFixture struct {
	bootstrap    []string
	appKey       [32]byte
	hostKey      string
	webPort      int // the TCP echo server
	refusedPort  int // a port nothing listens on: the target of the refused service
	refusedLocal int // the port the engine's listener for refused takes (remembered at connect), so it is not refusedPort
	echoUDP      int // the UDP echo server, the target of the udp service
}

// directReply is a reply the engine peer gave, with its line as it came, for the checks on the raw bytes.
type directReply struct {
	peerLine
	raw string
}

// peerEvent is an event line of the engine peer that the tests read: a reject, or the VPN front's port.
type peerEvent struct {
	Event   string `json:"event"`
	Host    string `json:"host"`
	Service string `json:"service"`
	Code    string `json:"code"`
	Reason  string `json:"reason"`
	Port    int    `json:"port"`
}

// startDirectHost starts the echo servers and a holebridge host child process with the four services of the direct
// tests: web (tcp, echo), refused (tcp, closed port), slow (tcp, blackhole) and flow-only (udp). The LAN route is off.
func startDirectHost(t *testing.T) directFixture {
	t.Helper()
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	// The engine and the host share this machine, so the engine's listener must not take refusedPort: a listener there
	// would answer the host's dial, and the stream would loop back to the host until a limit refused it (code 2). The
	// app's remembered port (directPorts) is taken first, so the listener binds refusedLocal instead.
	// The echo servers are started first, so that their ports are held while the closed ports are picked.
	webPort := StartEchoTCP(t)
	echoUDP := StartEchoUDP(t)
	ports := closedTCPPorts(t, 2)
	fx := directFixture{
		bootstrap:    bootstrap,
		appKey:       appKey,
		hostKey:      hostKey,
		webPort:      webPort,
		refusedPort:  ports[0],
		refusedLocal: ports[1],
		echoUDP:      echoUDP,
	}
	StartHost(t, bootstrap, directHostJSON(t, fx), appKey)
	return fx
}

// directHostJSON is the host.json of the direct tests' host (see startDirectHost).
func directHostJSON(t *testing.T, fx directFixture) string {
	t.Helper()
	hostJSON, err := json.Marshal(map[string]any{
		"key": fx.hostKey,
		"services": map[string]any{
			directWeb:     map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", fx.webPort), "kind": "tcp"},
			directRefused: map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", fx.refusedPort), "kind": "tcp"},
			directSlow:    map[string]any{"target": directBlackhole, "kind": "tcp"},
			directFlows:   map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", fx.echoUDP), "kind": "udp"},
		},
		"lan":    map[string]any{"enabled": false},
		"limits": map[string]any{"targetConnectTimeout": directConnectTO},
	})
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	return string(hostJSON)
}

// closedTCPPorts returns n different ports on 127.0.0.1 that nothing listens on: they were free a moment ago. They are
// picked while every earlier one is still held, so the n are different.
func closedTCPPorts(t *testing.T, n int) []int {
	t.Helper()
	var held []net.Listener
	defer func() {
		for _, ln := range held {
			ln.Close()
		}
	}()
	var ports []int
	for i := 0; i < n; i++ {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatalf("listen for a free port: %v", err)
		}
		held = append(held, ln)
		ports = append(ports, ln.Addr().(*net.TCPAddr).Port)
	}
	return ports
}

// directConnectCmd is the connect command for the host of the test, as the engine peer takes it. ports are the remembered
// ports of the services (the ones the app saved), which the engine's listeners take first.
func directConnectCmd(hostKey string, appKey [32]byte, ports []any) map[string]any {
	return map[string]any{
		"cmd":    "connect",
		"host":   directHost,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   "127.0.0.1",
		"ports":  ports,
	}
}

// directPorts are the remembered ports the direct tests connect with: refused's listener takes refusedLocal.
func directPorts(fx directFixture) []any {
	return []any{map[string]any{"service": directRefused, "port": fx.refusedLocal}}
}

// directConnect connects the engine to the fixture's host, and fails the test unless the connect succeeds on the direct
// route.
func directConnect(t *testing.T, e *enginePeer, fx directFixture) directReply {
	t.Helper()
	id := e.issue(t, directConnectCmd(fx.hostKey, fx.appKey, directPorts(fx)))
	rep := e.wait(t, []int{id}, harnessConnectTimeout)[id]
	if !rep.OK {
		t.Fatalf("connect %s: %s %s; events: %v", directHost, rep.Code, rep.Detail, e.events)
	}
	if rep.Route != "direct" {
		t.Fatalf("connect route is %q, want direct (LAN is off and the testnet is loopback)", rep.Route)
	}
	return directReply{peerLine: rep.peerLine, raw: rep.raw}
}

// issue sends one command to the engine peer without waiting for its reply, and returns the id the reply will carry.
// Several commands can be in flight; wait collects their replies.
func (e *enginePeer) issue(t *testing.T, cmd map[string]any) int {
	t.Helper()
	e.nextID++
	cmd["id"] = e.nextID
	e.peer.send(cmd)
	return e.nextID
}

// wait reads the engine peer's lines until every id in ids has its reply. Events that arrive meanwhile are kept in
// e.events. A reply for an id that no command of this wait sent is a failure.
func (e *enginePeer) wait(t *testing.T, ids []int, timeout time.Duration) map[int]directReply {
	t.Helper()
	want := make(map[int]bool, len(ids))
	for _, id := range ids {
		want[id] = true
	}
	got := make(map[int]directReply, len(ids))
	for len(got) < len(ids) {
		var raw json.RawMessage
		e.peer.receive(&raw, timeout, "a reply from the engine peer")
		var line peerLine
		if err := json.Unmarshal(raw, &line); err != nil {
			t.Fatalf("engine peer line is not JSON: %q", raw)
		}
		if line.Event != "" {
			e.events = append(e.events, string(raw))
			continue
		}
		if !want[line.ID] {
			t.Fatalf("engine peer replied to id %d, which this wait did not send: %s", line.ID, raw)
		}
		got[line.ID] = directReply{peerLine: line, raw: string(raw)}
	}
	return got
}

// directCmd sends one command, waits for its reply, and fails the test when the peer does not say ok.
func directCmd(t *testing.T, e *enginePeer, cmd map[string]any) directReply {
	t.Helper()
	name := cmd["cmd"]
	id := e.issue(t, cmd)
	rep := e.wait(t, []int{id}, harnessIOTimeout)[id]
	if !rep.OK {
		t.Fatalf("%v: %s %s", name, rep.Code, rep.Detail)
	}
	return rep
}

// directOpen opens a local connection to the engine's listener on port, which opens a stream of the service that port
// belongs to, and returns the connection's id. The connection is up before the host answers the stream.
func directOpen(t *testing.T, e *enginePeer, port int) int {
	t.Helper()
	return directCmd(t, e, map[string]any{"cmd": "open", "port": port}).Conn
}

// awaitEvent returns the first event named name whose service is service (any service when service is empty). Events
// already kept are searched first; then the peer's lines are read until one comes or directEventWait runs out.
func (e *enginePeer) awaitEvent(t *testing.T, name, service string) peerEvent {
	t.Helper()
	deadline := time.Now().Add(directEventWait)
	for {
		for _, raw := range e.events {
			var ev peerEvent
			if json.Unmarshal([]byte(raw), &ev) == nil && ev.Event == name && (service == "" || ev.Service == service) {
				return ev
			}
		}
		left := time.Until(deadline)
		if left <= 0 {
			t.Fatalf("no %s event (service %q) within %v; events: %v", name, service, directEventWait, e.events)
		}
		var raw json.RawMessage
		e.peer.receive(&raw, left, "an event from the engine peer")
		var line peerLine
		if err := json.Unmarshal(raw, &line); err != nil {
			t.Fatalf("engine peer line is not JSON: %q", raw)
		}
		if line.Event == "" {
			t.Fatalf("engine peer replied to id %d with no command outstanding: %s", line.ID, raw)
		}
		e.events = append(e.events, string(raw))
	}
}

// checkReject fails the test unless ev is the reject the engine reports for service: the host name, the HB code and the
// reason (lib/engine.js REJECT_CODE and REJECT_REASON).
func checkReject(t *testing.T, ev peerEvent, service, code, reason string) {
	t.Helper()
	if ev.Host != directHost || ev.Service != service || ev.Code != code || ev.Reason != reason {
		t.Fatalf("reject for %s is host %q service %q code %q reason %q; want host %q service %q code %q reason %q",
			service, ev.Host, ev.Service, ev.Code, ev.Reason, directHost, service, code, reason)
	}
}

// randomBytes returns n random bytes.
func randomBytes(t *testing.T, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatalf("random bytes: %v", err)
	}
	return b
}

// b64 encodes data for an engine peer command.
func b64(data []byte) string {
	return base64.StdEncoding.EncodeToString(data)
}

// unb64 decodes the data of an engine peer reply.
func unb64(t *testing.T, s string) []byte {
	t.Helper()
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		t.Fatalf("reply data is not base64: %v", err)
	}
	return b
}

// socksConnect asks the VPN front at 127.0.0.1:port to CONNECT to ip:dport (RFC 1928: no authentication, an IPv4 address)
// and returns the reply code. A failed open is answered with a code, not with a closed socket, so the code is read.
func socksConnect(t *testing.T, port int, ip [4]byte, dport int) byte {
	t.Helper()
	c, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), harnessIOTimeout)
	if err != nil {
		t.Fatalf("dial the VPN front: %v", err)
	}
	defer c.Close()
	if err := c.SetDeadline(time.Now().Add(harnessIOTimeout)); err != nil {
		t.Fatalf("set the VPN front deadline: %v", err)
	}
	if _, err := c.Write([]byte{5, 1, 0}); err != nil {
		t.Fatalf("SOCKS greeting: %v", err)
	}
	var greet [2]byte
	if _, err := io.ReadFull(c, greet[:]); err != nil {
		t.Fatalf("SOCKS greeting reply: %v", err)
	}
	if greet != [2]byte{5, 0} {
		t.Fatalf("the VPN front answered the greeting with %v, want no authentication", greet)
	}
	req := []byte{5, 1, 0, 1, ip[0], ip[1], ip[2], ip[3], byte(dport >> 8), byte(dport)}
	if _, err := c.Write(req); err != nil {
		t.Fatalf("SOCKS request: %v", err)
	}
	var reply [10]byte
	if _, err := io.ReadFull(c, reply[:]); err != nil {
		t.Fatalf("SOCKS reply: %v", err)
	}
	if reply[0] != 5 {
		t.Fatalf("SOCKS reply has version %d, want 5", reply[0])
	}
	return reply[1]
}

// TestDirect_HandshakeMatchesHostJSON: the engine's connect reply lists each service of host.json with its name, kind
// and port hint, and the target's address appears nowhere in what the engine gets from the host.
func TestDirect_HandshakeMatchesHostJSON(t *testing.T) {
	fx := startDirectHost(t)
	engine := StartEngine(t, fx.bootstrap)
	rep := directConnect(t, engine, fx)

	// Kind 3 is tcp and 4 is udp (spec/ipc.md, Encoding). The port hint is the target's port: a hint for the app's local
	// listener, which the handshake carries (docs/architecture.md, Handshake).
	want := map[string]struct{ kind, port int }{
		directWeb:     {3, fx.webPort},
		directRefused: {3, fx.refusedPort},
		directSlow:    {3, 9},
		directFlows:   {4, fx.echoUDP},
	}
	if len(rep.Services) != len(want) {
		t.Fatalf("connect reply lists %d services, want %d: %+v", len(rep.Services), len(want), rep.Services)
	}
	for _, s := range rep.Services {
		w, ok := want[s.Name]
		if !ok {
			t.Fatalf("connect reply lists service %q, which host.json does not have", s.Name)
		}
		if s.Kind != w.kind || s.PortHint != w.port {
			t.Errorf("service %s: kind %d port hint %d, want kind %d port hint %d", s.Name, s.Kind, s.PortHint, w.kind, w.port)
		}
	}
	for _, addr := range []string{"127.0.0.1", "192.0.2.1"} {
		if strings.Contains(rep.raw, addr) {
			t.Errorf("the connect reply carries the address %s of a target: %s", addr, rep.raw)
		}
	}
	// The bytes the host sent, as the engine decoded them (the handshake event of engine-peer.js): no target address in them.
	handshake := engineHandshake(t, engine)
	if !bytes.Contains(handshake, []byte(directWeb)) {
		t.Fatalf("the handshake bytes do not name the web service: %x", handshake)
	}
	for _, addr := range []string{"127.0.0.1", "192.0.2.1"} {
		if bytes.Contains(handshake, []byte(addr)) {
			t.Errorf("the handshake bytes carry the address %s of a target: %x", addr, handshake)
		}
	}
}

// engineHandshake returns the first handshake bytes the engine peer reported as decoded from the host (its handshake
// events). It fails the test when the engine decoded none.
func engineHandshake(t *testing.T, e *enginePeer) []byte {
	t.Helper()
	for _, raw := range e.events {
		var ev struct {
			Event string `json:"event"`
			Raw   string `json:"raw"`
		}
		if json.Unmarshal([]byte(raw), &ev) == nil && ev.Event == "handshake" {
			return unb64(t, ev.Raw)
		}
	}
	t.Fatalf("the engine decoded no handshake from the host; events: %v", e.events)
	return nil
}

// TestDirect_TenMegabyteEcho: 10 MB sent through the web service come back intact, in 32 KB sends.
func TestDirect_TenMegabyteEcho(t *testing.T) {
	fx := startDirectHost(t)
	engine := StartEngine(t, fx.bootstrap)
	rep := directConnect(t, engine, fx)
	conn := directOpen(t, engine, servicePort(t, rep.peerLine, directWeb))

	payload := randomBytes(t, directEchoBytes)
	for off := 0; off < len(payload); off += directChunkBytes {
		end := min(off+directChunkBytes, len(payload))
		send := directCmd(t, engine, map[string]any{"cmd": "send", "conn": conn, "data": b64(payload[off:end])})
		if !bytes.Equal(unb64(t, send.Data), payload[off:end]) {
			t.Fatalf("the echo of bytes %d to %d differs from what was sent", off, end)
		}
	}
	directCmd(t, engine, map[string]any{"cmd": "close-conn", "conn": conn})
}

// engineBytesIn asks the engine for its status and returns the data bytes it has received from the host so far.
func engineBytesIn(t *testing.T, e *enginePeer) uint64 {
	t.Helper()
	directCmd(t, e, map[string]any{"cmd": "status", "host": directHost})
	for i := len(e.events) - 1; i >= 0; i-- {
		var ev struct {
			Event   string `json:"event"`
			BytesIn uint64 `json:"bytesIn"`
		}
		if json.Unmarshal([]byte(e.events[i]), &ev) == nil && ev.Event == "status" {
			return ev.BytesIn
		}
	}
	t.Fatalf("the engine sent no status event after the status command; events: %v", e.events)
	return 0
}

// awaitStall polls the engine until the bytes it receives from the host stop growing (three polls, 200 ms apart, give the
// same count) and returns that count. It fails the test if they keep growing for 20 s.
func awaitStall(t *testing.T, e *enginePeer) uint64 {
	t.Helper()
	last, same := uint64(0), 0
	deadline := time.Now().Add(20 * time.Second)
	for same < 3 {
		if time.Now().After(deadline) {
			t.Fatalf("the engine kept receiving from the host for 20 s with the slow socket paused: %d bytes in", last)
		}
		time.Sleep(200 * time.Millisecond)
		if now := engineBytesIn(t, e); now == last {
			same++
		} else {
			last, same = now, 0
		}
	}
	return last
}

// TestDirect_TwentyStreamsOneSlowReader: twenty streams open at once. The local socket of stream 0 stops reading, and
// 16 MB go into it. The test waits until the engine stops receiving on that stream (awaitStall) and asserts that the
// stream stalled short of its total, so the echo cannot finish while the socket is paused. The window of the stream (2 MB)
// and the socket buffers in front of the paused socket hold far less than 16 MB, so the stall is what the test sees. Only
// then do the other nineteen echo 16 KB each, within 10 s. Once stream 0 reads again, its whole echo comes back intact and
// in order.
func TestDirect_TwentyStreamsOneSlowReader(t *testing.T) {
	fx := startDirectHost(t)
	engine := StartEngine(t, fx.bootstrap)
	rep := directConnect(t, engine, fx)
	port := servicePort(t, rep.peerLine, directWeb)

	var opens []int
	for i := 0; i < directStreams; i++ {
		opens = append(opens, engine.issue(t, map[string]any{"cmd": "open", "port": port}))
	}
	opened := engine.wait(t, opens, harnessIOTimeout)
	conns := make([]int, directStreams)
	for i, id := range opens {
		if !opened[id].OK {
			t.Fatalf("open stream %d: %s %s", i, opened[id].Code, opened[id].Detail)
		}
		conns[i] = opened[id].Conn
	}

	slow := conns[0]
	directCmd(t, engine, map[string]any{"cmd": "pause-conn", "conn": slow})
	slowBytes := randomBytes(t, directSlowBytes)
	var writes []int
	for off := 0; off < len(slowBytes); off += directChunkBytes {
		end := min(off+directChunkBytes, len(slowBytes))
		writes = append(writes, engine.issue(t, map[string]any{"cmd": "write", "conn": slow, "data": b64(slowBytes[off:end])}))
	}
	for id, r := range engine.wait(t, writes, harnessIOTimeout) {
		if !r.OK {
			t.Fatalf("write %d to the slow stream: %s %s", id, r.Code, r.Detail)
		}
	}
	stalledAt := awaitStall(t, engine)
	if stalledAt >= uint64(len(slowBytes)) {
		t.Fatalf("the slow stream did not stall: the engine received %d of %d echo bytes while its socket was paused", stalledAt, len(slowBytes))
	}
	t.Logf("the slow stream stalled at %d of %d bytes", stalledAt, len(slowBytes))

	small := make([][]byte, directStreams)
	var sends []int
	streamOf := map[int]int{}
	for i := 1; i < directStreams; i++ {
		small[i] = randomBytes(t, directSmallBytes)
		id := engine.issue(t, map[string]any{"cmd": "send", "conn": conns[i], "data": b64(small[i])})
		sends = append(sends, id)
		streamOf[id] = i
	}
	echoes := engine.wait(t, sends, 10*time.Second)
	for _, id := range sends {
		i := streamOf[id]
		r := echoes[id]
		if !r.OK {
			t.Fatalf("stream %d did not echo while stream 0 was paused: %s %s", i, r.Code, r.Detail)
		}
		if !bytes.Equal(unb64(t, r.Data), small[i]) {
			t.Fatalf("stream %d echoed bytes that differ from what it sent", i)
		}
	}

	directCmd(t, engine, map[string]any{"cmd": "resume-conn", "conn": slow})
	for off := 0; off < len(slowBytes); off += directChunkBytes {
		end := min(off+directChunkBytes, len(slowBytes))
		r := directCmd(t, engine, map[string]any{"cmd": "read", "conn": slow, "bytes": end - off})
		if !bytes.Equal(unb64(t, r.Data), slowBytes[off:end]) {
			t.Fatalf("the slow stream's echo of bytes %d to %d differs from what was sent", off, end)
		}
	}
	for _, c := range conns {
		directCmd(t, engine, map[string]any{"cmd": "close-conn", "conn": c})
	}
}

// TestDirect_RejectCodes: a stream the host refuses comes back to the engine as a reject event with the HB code and the
// reason of the wire code. Code 3 is a refused target, code 4 a target that does not answer, code 1 a stream to a udp
// service (see the file comment). The host runs in this process, and its Options.Dial stands for the targets: the
// target 127.0.0.1:1 refuses at once, and the other target never answers, so the host's connect timeout gives code 4.
// Neither result depends on the machine's network or on a closed port staying free.
func TestDirect_RejectCodes(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	echoUDP := StartEchoUDP(t)
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr == "127.0.0.1:1" {
			return nil, &net.OpError{Op: "dial", Net: network, Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)}
		}
		<-ctx.Done()
		return nil, ctx.Err()
	}
	startInProcessHost(t, bootstrap, appKey, hostKey,
		map[string]any{
			directRefused: map[string]any{"target": "127.0.0.1:1", "kind": "tcp"},
			directSlow:    map[string]any{"target": "127.0.0.1:2", "kind": "tcp"},
			directFlows:   map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echoUDP), "kind": "udp"},
		},
		map[string]any{"targetConnectTimeout": directConnectTO}, dial, nil)

	engine := StartEngine(t, bootstrap)
	id := engine.issue(t, directConnectCmd(hostKey, appKey, []any{}))
	rep := engine.wait(t, []int{id}, harnessConnectTimeout)[id]
	if !rep.OK {
		t.Fatalf("connect %s: %s %s; events: %v", directHost, rep.Code, rep.Detail, engine.events)
	}
	if rep.Route != "direct" {
		t.Fatalf("connect route is %q, want direct (LAN is off and the testnet is loopback)", rep.Route)
	}

	directOpen(t, engine, servicePort(t, rep.peerLine, directRefused))
	checkReject(t, engine.awaitEvent(t, "reject", directRefused), directRefused,
		"HB-TARGET-REFUSED", "target refused the connection")

	directOpen(t, engine, servicePort(t, rep.peerLine, directSlow))
	checkReject(t, engine.awaitEvent(t, "reject", directSlow), directSlow,
		"HB-TARGET-TIMEOUT", "target did not answer in time")

	// The engine binds no TCP listener for a udp service, so the stream goes through the VPN front, as a VPN app's would.
	directCmd(t, engine, map[string]any{"cmd": "vpn-start", "services": []any{
		map[string]any{"host": directHost, "service": directFlows, "address": directVPNAddr, "port": 80},
	}})
	vpnPort := engine.awaitEvent(t, "vpn", "").Port
	if reply := socksConnect(t, vpnPort, [4]byte{198, 18, 0, 2}, 80); reply != socksGeneralFailure {
		t.Fatalf("the VPN front answered the CONNECT with SOCKS reply %#x, want general failure %#x", reply, socksGeneralFailure)
	}
	checkReject(t, engine.awaitEvent(t, "reject", directFlows), directFlows,
		"HB-UNKNOWN-SERVICE", "unknown service")
}

// startInProcessHost runs a host in this process on the testnet of bootstrap, with the application key and host key given.
// services is host.json's "services" object, limits its "limits" object (nil for none), dial replaces the dial to the
// services' targets (nil for the host's own dialer), and before is called after host.New and before Run (nil for none),
// which is where a test seam is set. It returns once the host logs "listening". The host stops when the test ends.
func startInProcessHost(t *testing.T, bootstrap []string, appKey [32]byte, hostKey string,
	services, limits map[string]any, dial func(ctx context.Context, network, addr string) (net.Conn, error),
	before func(h *host.Host)) {
	t.Helper()
	dir := t.TempDir()
	conf := map[string]any{
		"key":      hostKey,
		"services": services,
		"lan":      map[string]any{"enabled": false},
	}
	if limits != nil {
		conf["limits"] = limits
	}
	hostJSON, err := json.Marshal(conf)
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, "host.json"), hostJSON, 0o600); err != nil {
		t.Fatalf("write host.json: %v", err)
	}
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatalf("load host.json: %v", err)
	}
	logs := &syncBuffer{}
	h, err := host.New(cfg, appKey, host.Options{
		DHT:  newHDGoNode(t, bootstrap),
		Dir:  dir,
		Dial: dial,
		Log:  slog.New(slog.NewTextHandler(logs, nil)),
	})
	if err != nil {
		t.Fatalf("new host: %v", err)
	}
	if before != nil {
		before(h)
	}
	ctx, cancel := context.WithCancel(context.Background())
	ran := make(chan error, 1)
	go func() { ran <- h.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		<-ran
	})
	deadline := time.Now().Add(harnessBannerTimeout)
	for !strings.Contains(logs.String(), "listening") {
		if time.Now().After(deadline) {
			t.Fatalf("the in-process host did not listen within %v: %s", harnessBannerTimeout, logs.String())
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// TestDirect_VersionMismatch: the host announces protocol version 2 and the engine speaks 1. The engine's connect fails
// with HB-VERSION-MISMATCH. The host runs in this process, on the same JS testnet, with the version seam.
func TestDirect_VersionMismatch(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	startInProcessHost(t, bootstrap, appKey, hostKey,
		map[string]any{directWeb: map[string]any{"target": "127.0.0.1:1", "kind": "tcp"}}, nil, nil,
		func(h *host.Host) { host.AnnounceVersionForTest(t, h, 2) })

	engine := StartEngine(t, bootstrap)
	id := engine.issue(t, directConnectCmd(hostKey, appKey, []any{}))
	rep := engine.wait(t, []int{id}, harnessConnectTimeout)[id]
	if rep.OK {
		t.Fatalf("connect succeeded against a host that announces version 2, route %q", rep.Route)
	}
	if rep.Code != "HB-VERSION-MISMATCH" {
		t.Fatalf("connect failed with %s %s, want HB-VERSION-MISMATCH", rep.Code, rep.Detail)
	}
}
