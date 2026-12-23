package interop

// UDP services between the Go host and the app engine, over the direct and LAN routes (docs/architecture.md, "UDP services"
// and "Limits"), HoleBridge-hb5.19.7. The host has one udp service on 127.0.0.1, whose target is a UDP server of this file
// (udpTarget). The engine binds the service's local UDP port, and the test sends datagrams to that port through the engine
// peer's udp command, one at a time, and checks that each reply is the datagram that was sent.
//
// UDP is lossy, so a datagram with no matching reply within udpAttemptWaitMs is sent again, up to udpAttempts sends. A
// reply counts only when its bytes are the bytes that were sent, so a late reply to an earlier send is passed over. The
// number of repeated sends is logged, and the test fails when it passes udpMaxResends, so a path that loses datagrams is
// not hidden by the resend. The oversize test runs the host in process (startInProcessHost), so that the host's byte
// counts can be read (host.Sessions); the drop counter of udpflow.Table is not exported, so it is not read here.
//
// Every test here has a name that starts with TestUdp_, so `CGO_ENABLED=0 go test ./interop/ -run Udp` runs them.

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/host"
)

const (
	udpService       = "udp-echo" // the udp service of the tests
	udpHost          = "udp-home" // the name the engine gives the host
	udpDatagrams     = 100        // datagrams per route
	udpMaxPayload    = 1144       // maxDatagram (docs/architecture.md, Limits): the largest payload that is delivered
	udpOversize      = 1201       // a payload over udpMaxPayload: dropped on each side
	udpAttempts      = 5          // sends of one datagram before the test fails
	udpMaxResends    = 3          // repeated sends allowed in one run of udpDatagrams: a healthy loopback path repeats none; a systematic loss exceeds this
	udpAttemptWaitMs = 2000       // how long one send waits for its reply, in milliseconds (engine-peer.js, waitMs)
	udpSilenceMs     = 2000       // how long a datagram that must get no reply is waited for, in milliseconds
	udpCountWait     = 5 * time.Second
)

// udpTarget is the service's target: a UDP server on 127.0.0.1 that echoes each datagram, sends back a datagram that starts
// with "BIG" as udpOversize bytes, and one that starts with "EDGE" as udpMaxPayload bytes. It keeps the length of every
// datagram it receives.
type udpTarget struct {
	port int
	mu   sync.Mutex
	got  []int
}

// startUDPTarget starts the target. It is closed when the test ends.
func startUDPTarget(t *testing.T) *udpTarget {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("udp target socket: %v", err)
	}
	t.Cleanup(func() { pc.Close() })
	tg := &udpTarget{port: pc.LocalAddr().(*net.UDPAddr).Port}
	go func() {
		buf := make([]byte, 64<<10)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			p := buf[:n]
			tg.mu.Lock()
			tg.got = append(tg.got, n)
			tg.mu.Unlock()
			switch {
			case bytes.HasPrefix(p, []byte("BIG")):
				pc.WriteTo(bytes.Repeat([]byte{'B'}, udpOversize), from)
			case bytes.HasPrefix(p, []byte("EDGE")):
				pc.WriteTo(bytes.Repeat([]byte{'E'}, udpMaxPayload), from)
			default:
				pc.WriteTo(p, from)
			}
		}
	}()
	return tg
}

// received returns the length of each datagram the target has received, in order.
func (tg *udpTarget) received() []int {
	tg.mu.Lock()
	defer tg.mu.Unlock()
	return append([]int(nil), tg.got...)
}

// udpServices is host.json's services object: the udp service, on the target's port.
func udpServices(targetPort int) map[string]any {
	return map[string]any{
		udpService: map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", targetPort), "kind": "udp"},
	}
}

// udpHostJSON is the host.json of a UDP test host, with the udp service and the given lan object.
func udpHostJSON(t *testing.T, hostKey string, targetPort int, lan map[string]any) string {
	t.Helper()
	b, err := json.Marshal(map[string]any{
		"key":      hostKey,
		"services": udpServices(targetPort),
		"lan":      lan,
	})
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	return string(b)
}

// startUDPLANHost starts the host of a LAN UDP test on free LAN ports. It retries on HB-LAN-PORT-IN-USE as startLANHost does.
func startUDPLANHost(t *testing.T, bootstrap []string, hostKey string, appKey [32]byte, targetPort int) (*hostProc, lanPorts) {
	t.Helper()
	for attempt := 1; ; attempt++ {
		ports := lanFreePorts(t)
		lan := map[string]any{"enabled": true, "discoveryPort": ports.discovery, "port": ports.tcp}
		h, err := startHostProc(t, bootstrap, udpHostJSON(t, hostKey, targetPort, lan), appKey)
		if err == nil {
			return h, ports
		}
		if !strings.Contains(err.Error(), "HB-LAN-PORT-IN-USE") || attempt == lanStartAttempts {
			t.Fatalf("%v", err)
		}
		t.Logf("attempt %d: a LAN port was taken before the host bound it, picking others", attempt)
	}
}

// udpConnect connects the engine to the host of a UDP test with the given lan block (nil for none), and fails the test
// unless the connect succeeds on route. Its ports hold the udp service's port.
func udpConnect(t *testing.T, e *enginePeer, hostKey string, appKey [32]byte, lan map[string]any, route string) peerLine {
	t.Helper()
	cmd := map[string]any{
		"cmd":    "connect",
		"host":   udpHost,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   "127.0.0.1",
		"ports":  []any{},
	}
	if lan != nil {
		cmd["lan"] = lan
	}
	reply := e.call(t, cmd, harnessConnectTimeout)
	if !reply.OK {
		t.Fatalf("connect %s: %s %s; events: %v", udpHost, reply.Code, reply.Detail, e.events)
	}
	if reply.Route != route {
		t.Fatalf("connect route is %q, want %q", reply.Route, route)
	}
	return reply
}

// udpSendUntil sends payload from the engine's local UDP port to the service, and returns the first reply that accept takes.
// A send with no accepted reply within udpAttemptWaitMs is sent again, up to udpAttempts sends. It returns the number of
// repeated sends.
func udpSendUntil(t *testing.T, e *enginePeer, port int, payload []byte, accept func(reply []byte) bool) int {
	t.Helper()
	for sends := 1; sends <= udpAttempts; sends++ {
		got := e.call(t, map[string]any{
			"cmd":    "udp",
			"port":   port,
			"data":   b64(payload),
			"waitMs": udpAttemptWaitMs,
		}, harnessIOTimeout)
		if got.OK && accept(unb64(t, got.Data)) {
			return sends - 1
		}
	}
	t.Fatalf("no reply to a %d-byte datagram sent to 127.0.0.1:%d after %d sends", len(payload), port, udpAttempts)
	return 0
}

// sameBytes returns an accept function for udpSendUntil that takes a reply equal to want.
func sameBytes(want []byte) func([]byte) bool {
	return func(got []byte) bool { return bytes.Equal(got, want) }
}

// udpPayload returns datagram i of a run: its index in the first four bytes, then random bytes. Datagram 0 is udpMaxPayload
// bytes, the largest that is delivered. The others are 4 to 1003 bytes long.
func udpPayload(t *testing.T, i int) []byte {
	t.Helper()
	size := 4 + (i*53)%1000
	if i == 0 {
		size = udpMaxPayload
	}
	p := randomBytes(t, size)
	binary.BigEndian.PutUint32(p, uint32(i))
	return p
}

// udpRoundTrips sends udpDatagrams datagrams one at a time from the engine's port, and fails the test unless each one
// comes back unchanged. It also fails as soon as the repeated sends pass udpMaxResends, so a lossy path fails in seconds.
func udpRoundTrips(t *testing.T, e *enginePeer, port int) {
	t.Helper()
	resends := 0
	for i := 0; i < udpDatagrams; i++ {
		payload := udpPayload(t, i)
		resends += udpSendUntil(t, e, port, payload, sameBytes(payload))
		if resends > udpMaxResends {
			t.Fatalf("%d sends were repeated by datagram %d, want at most %d: the path loses datagrams", resends, i, udpMaxResends)
		}
	}
	t.Logf("%d datagrams came back unchanged; %d sends were repeated", udpDatagrams, resends)
}

// engineStatus asks the engine for the host's status and returns the flows, bytesIn and bytesOut of its status event.
func engineStatus(t *testing.T, e *enginePeer) (flows, in, out uint64) {
	t.Helper()
	reply := e.call(t, map[string]any{"cmd": "status", "host": udpHost}, harnessIOTimeout)
	if !reply.OK {
		t.Fatalf("status of %s: %s %s", udpHost, reply.Code, reply.Detail)
	}
	for i := len(e.events) - 1; i >= 0; i-- {
		var ev struct {
			Event    string `json:"event"`
			Flows    uint64 `json:"flows"`
			BytesIn  uint64 `json:"bytesIn"`
			BytesOut uint64 `json:"bytesOut"`
		}
		if json.Unmarshal([]byte(e.events[i]), &ev) == nil && ev.Event == "status" {
			return ev.Flows, ev.BytesIn, ev.BytesOut
		}
	}
	t.Fatalf("the engine sent no status event after the status command; events: %v", e.events)
	return 0, 0, 0
}

// hostCounts returns the bytes the host's one session has received from the app and sent to it (host.Sessions).
func hostCounts(t *testing.T, h *host.Host) (in, out uint64) {
	t.Helper()
	s := h.Sessions()
	if len(s) != 1 {
		t.Fatalf("the host has %d sessions, want 1: %+v", len(s), s)
	}
	return s[0].BytesIn, s[0].BytesOut
}

// awaitHostOut polls the host until its BytesOut satisfies ok, and fails the test when it does not within udpCountWait. The
// host counts a reply once it is sent, so the count may lag the reply by a moment.
func awaitHostOut(t *testing.T, h *host.Host, ok func(out uint64) bool, want string) uint64 {
	t.Helper()
	deadline := time.Now().Add(udpCountWait)
	for {
		_, out := hostCounts(t, h)
		if ok(out) {
			return out
		}
		if time.Now().After(deadline) {
			t.Fatalf("the host's BytesOut is %d, want %s", out, want)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// engineLogCount returns how many lines of the engine's stderr name code.
func engineLogCount(e *enginePeer, code string) int {
	return strings.Count(e.peer.stderr.String(), code)
}

// TestUdp_HundredDatagramsDirect: the engine connects over the direct route (no LAN block). 100 datagrams go through the
// udp service and each comes back unchanged. Datagram 0 is udpMaxPayload bytes, the largest one that is delivered.
func TestUdp_HundredDatagramsDirect(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	target := startUDPTarget(t)
	StartHost(t, bootstrap, udpHostJSON(t, hostKey, target.port, map[string]any{"enabled": false}), appKey)
	engine := StartEngine(t, bootstrap)
	reply := udpConnect(t, engine, hostKey, appKey, nil, "direct")
	udpRoundTrips(t, engine, servicePort(t, reply, udpService))
}

// TestUdp_HundredDatagramsLAN: the engine connects with the host's LAN block, so the route is lan, and 100 datagrams go
// through the udp service over it, each one coming back unchanged. As in lan_test.go, loopback-lan is sent first, so the
// engine's own LAN search sweeps only the loopback address.
func TestUdp_HundredDatagramsLAN(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	target := startUDPTarget(t)
	_, ports := startUDPLANHost(t, bootstrap, hostKey, appKey, target.port)
	engine := StartEngine(t, bootstrap)
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s %s", loop.Code, loop.Detail)
	}
	reply := udpConnect(t, engine, hostKey, appKey, lanConnectBlock(ports), "lan")
	udpRoundTrips(t, engine, servicePort(t, reply, udpService))
}

// TestUdp_FlowSurvivesAShorterHostIdle: the host forgets a flow after the service's idle time of 1 s, which the engine
// does not know. A datagram after 7 s of quiet, on the same local socket, still reaches the target and comes back at the
// first send: the engine announces the flow again (app/engine/lib/udp.js, ANNOUNCE_MS).
func TestUdp_FlowSurvivesAShorterHostIdle(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	target := startUDPTarget(t)
	services := udpServices(target.port)
	services[udpService].(map[string]any)["idle"] = "1s"
	startInProcessHost(t, bootstrap, appKey, hostKey, services, nil, nil, nil)
	engine := StartEngine(t, bootstrap)
	port := servicePort(t, udpConnect(t, engine, hostKey, appKey, nil, "direct"), udpService)
	udpSendUntil(t, engine, port, []byte("before"), sameBytes([]byte("before")))
	time.Sleep(7 * time.Second)
	if again := udpSendUntil(t, engine, port, []byte("after"), sameBytes([]byte("after"))); again != 0 {
		t.Fatalf("the datagram after the quiet spell needed %d more sends, want 0", again)
	}
}

// TestUdp_OversizeDatagramDroppedOnBothSides: on the direct route, a datagram over udpMaxPayload is dropped on each side.
// The app side: the engine drops a 1201-byte datagram from the app, so no reply comes back, the host receives none of its
// bytes, the target never gets a datagram of that length, the engine's bytesOut does not move, and the engine logs
// HB-UDP-TOO-LARGE once for the flow, however many oversize datagrams the flow sends. The host side: the target answers
// "BIG" with 1201 bytes, the host drops that reply, so the app gets no reply and the host's BytesOut does not move. The
// boundary holds on the host side too: the target answers "EDGE" with udpMaxPayload bytes, the host sends them, the app
// receives them, and the host's BytesOut moves by exactly udpMaxPayload.
// The engine has no drop counter in its status, and the host's drop counter (udpflow Dropped.TooLarge) is not exported, so
// the drops are read from the bytes each side reports and from the engine's log.
func TestUdp_OversizeDatagramDroppedOnBothSides(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	target := startUDPTarget(t)
	var hh *host.Host
	startInProcessHost(t, bootstrap, appKey, hostKey, udpServices(target.port), nil, nil,
		func(h *host.Host) { hh = h })
	engine := StartEngine(t, bootstrap)
	reply := udpConnect(t, engine, hostKey, appKey, nil, "direct")
	port := servicePort(t, reply, udpService)

	// The first datagram opens the flow, so the oversize datagrams below belong to a flow that already exists.
	udpSendUntil(t, engine, port, []byte("hello"), sameBytes([]byte("hello")))
	awaitHostOut(t, hh, func(out uint64) bool { return out >= uint64(len("hello")) }, ">= 5")
	hostInBase, _ := hostCounts(t, hh)
	_, _, engineOutBase := engineStatus(t, engine)

	// App side: two oversize datagrams from the app. Each must get no reply within udpSilenceMs.
	for i := 0; i < 2; i++ {
		got := engine.call(t, map[string]any{
			"cmd":    "udp",
			"port":   port,
			"data":   b64(randomBytes(t, udpOversize)),
			"waitMs": udpSilenceMs,
		}, harnessIOTimeout)
		if got.OK {
			t.Fatalf("a %d-byte datagram from the app got a reply of %d bytes: the engine should drop it", udpOversize, len(unb64(t, got.Data)))
		}
	}
	for _, n := range target.received() {
		if n == udpOversize {
			t.Fatalf("the target received a %d-byte datagram: the oversize datagram got past the engine and the host", udpOversize)
		}
	}
	if in, _ := hostCounts(t, hh); in != hostInBase {
		t.Fatalf("the host's BytesIn moved from %d to %d on oversize datagrams the host should never receive", hostInBase, in)
	}
	if _, _, out := engineStatus(t, engine); out != engineOutBase {
		t.Fatalf("the engine's bytesOut moved from %d to %d: a dropped datagram is counted as sent", engineOutBase, out)
	}
	deadline := time.Now().Add(udpCountWait)
	for engineLogCount(engine, "HB-UDP-TOO-LARGE") == 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if n := engineLogCount(engine, "HB-UDP-TOO-LARGE"); n != 1 {
		t.Fatalf("the engine logged HB-UDP-TOO-LARGE %d times for one flow with two oversize datagrams, want 1; stderr: %s",
			n, engine.peer.stderr.String())
	}

	// The flow is still open after the drops: an ordinary datagram comes back.
	udpSendUntil(t, engine, port, []byte("after"), sameBytes([]byte("after")))

	// Host side: the target's reply to BIG is oversize, so the host drops it. The app gets no reply, and the byte counts of
	// both sides stay where they were.
	_, engineInBefore, _ := engineStatus(t, engine)
	_, hostOutBefore := hostCounts(t, hh)
	big := engine.call(t, map[string]any{
		"cmd":    "udp",
		"port":   port,
		"data":   b64([]byte("BIG")),
		"waitMs": udpSilenceMs,
	}, harnessIOTimeout)
	if big.OK {
		t.Fatalf("a reply of %d bytes came back for BIG: the host should drop it", len(unb64(t, big.Data)))
	}
	if _, out := hostCounts(t, hh); out != hostOutBefore {
		t.Fatalf("the host's BytesOut moved from %d to %d on a reply it dropped", hostOutBefore, out)
	}
	if _, in, _ := engineStatus(t, engine); in != engineInBefore {
		t.Fatalf("the engine's bytesIn moved from %d to %d on a reply it did not get", engineInBefore, in)
	}

	// The boundary: a reply of exactly udpMaxPayload bytes goes through the host and reaches the app.
	_, engineInEdgeBase, _ := engineStatus(t, engine)
	_, hostOutEdgeBase := hostCounts(t, hh)
	edge := engine.call(t, map[string]any{
		"cmd":    "udp",
		"port":   port,
		"data":   b64([]byte("EDGE")),
		"waitMs": udpAttemptWaitMs,
	}, harnessIOTimeout)
	if !edge.OK {
		t.Fatalf("no reply to EDGE: the host should send a reply of %d bytes: %s %s", udpMaxPayload, edge.Code, edge.Detail)
	}
	if !bytes.Equal(unb64(t, edge.Data), bytes.Repeat([]byte{'E'}, udpMaxPayload)) {
		t.Fatalf("the reply to EDGE is not the %d bytes the target sent", udpMaxPayload)
	}
	awaitHostOut(t, hh, func(out uint64) bool { return out == hostOutEdgeBase+udpMaxPayload },
		fmt.Sprintf("%d", hostOutEdgeBase+udpMaxPayload))
	if _, in, _ := engineStatus(t, engine); in != engineInEdgeBase+udpMaxPayload {
		t.Fatalf("the engine's bytesIn is %d after the %d-byte reply, want %d", in, udpMaxPayload, engineInEdgeBase+udpMaxPayload)
	}
}
