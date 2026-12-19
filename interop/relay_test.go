// Interop tests for the relay route (docs/architecture.md, "Relay route"): the Go host and the JS app engine meet through
// a holebridge relay. The host runs in this process (internal/host) on a Go HyperDHT node of the JS testnet, with
// host.json's relay set; the relay runs (internal/relay) on another Go node; the engine is interop/engine/engine-peer.js,
// which runs app/engine/lib under bare, as the harness does.
//
// The engine's connect reply carries the route the engine reports. For a session that came through the relay, the host
// sets handshake flag bit 6 and the engine reports route relay (decisions D39, docs/architecture.md, Encoding), and the
// tests check that route. They also check the two facts that show the relay carried the bytes: the relay has paired a
// connection (Relay.Pairings, blindrelay Server.Pairings), and the host lists its session on the relay route
// (Host.Sessions). The host's DHT is forced off the direct path (hyperdht.ForceRelayForTest), so its stream can only be
// claimed by a relay pairing, and the forced host runs no hole-punch responder, so a punch of the engine gets no direct path. The engine
// offers the relay only when its own NAT randomizes, which a loopback testnet never does. So the engine peer's DHT
// stands in for a randomized NAT (standInForRelay in engine-peer.js), and nothing else of its DHT changes: it keeps the
// firewall state dht-rpc gives a node that is not open. The engine's relay code runs unchanged: the member key pair as
// its DHT key pair, and the relayThrough policy offered at connect. The two retry tests take no stand-in: their engine's
// first dial fails with a punch code (fail-next-dial in engine-peer.js), and the engine retries once with the relay forced
// (lib/connect.js).
//
// The keys are the test values: the relay key is the relayKeys vector under the harness application key. The other
// relay key of the refusal test is random and never printed. No key goes on a command line or into the environment.
package interop

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/relay"
	"github.com/andrewloable/HoleBridge/internal/testvec"
	"github.com/andrewloable/HoleBridge/pears/hyperdht"
)

const (
	relayEchoBytes  = 1 << 20  // the echo carries this many bytes, one MiB
	relayChunkBytes = 32 << 10 // each send carries this many. The reply line holds the base64 of the bytes, and the
	// line reader of the JS peers (jsNode.readLines) stops at bufio's 64 KiB default, so one 1 MiB send would be lost.
	relayAwaitTimeout = 10 * time.Second // how long the host's session list may take to show the relayed session
)

// relayTestKey returns the normalized relay key of the relayKeys vector under appKey, the first one whose text differs from
// the host key's text (harnessKeys). The texts must differ: a host or an engine that took the host key text for the relay
// key would otherwise pass every relay test. The key is a test value; a test never prints it.
func relayTestKey(t *testing.T, appKey [32]byte) string {
	t.Helper()
	_, typed := harnessKeys(t)
	hostSymbols := strings.ReplaceAll(typed, "-", "")
	var v struct {
		RelayKeys []struct {
			AppKey     string `json:"appKey"`
			Normalized string `json:"normalized"`
		} `json:"relayKeys"`
	}
	testvec.Load(t, "key-derivation.json", &v)
	for _, k := range v.RelayKeys {
		if !bytes.Equal(testvec.Hex(t, k.AppKey), appKey[:]) {
			continue
		}
		key := string(testvec.Hex(t, k.Normalized))
		if key == hostSymbols {
			continue
		}
		if len(key) != 9 {
			t.Fatalf("the test relay key has %d symbols, want 9", len(key))
		}
		return key
	}
	t.Fatalf("key-derivation.json has no relay key under the test application key whose text differs from the host key's")
	return ""
}

// TestRelay_KeyTextsDiffer: the relay key of the relay tests and the host key of the same tests have different texts, so
// a mix-up of the two (see TestRelay_EngineEchoesOneMebibyteThroughRelay) cannot pass unnoticed. It needs no testnet and
// no engine.
func TestRelay_KeyTextsDiffer(t *testing.T) {
	appKey, typed := harnessKeys(t)
	relayKey := relayTestKey(t, appKey)
	if relayKey == strings.ReplaceAll(typed, "-", "") {
		t.Fatalf("the relay key and the host key have the same text, so a mix-up of the two would go unnoticed")
	}
}

// relayStartServer runs a holebridge relay (internal/relay) on a Go node of the testnet of bootstrap, under relayKey, and
// returns it. The relay stops when the test ends.
func relayStartServer(t *testing.T, bootstrap []string, relayKey string, appKey [32]byte) *relay.Relay {
	t.Helper()
	d := newHDGoNode(t, bootstrap)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	r, err := relay.Run(ctx, relayKey, appKey, d, slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatalf("relay.Run: %v", err)
	}
	return r
}

// relayStartHost runs the Go host in this process: its config is host.json with the key, the relay key and one TCP
// service, the echo server on echoPort, and the LAN off. The host's DHT is a Go node of the testnet of bootstrap, ephemeral
// as the server of the RelayGoServerJSClient case in hyperdht_test.go is. Its default key pair is the member pair of
// relayKey (the one the relay admits), and it is forced off the direct path. The host listens until the test ends. It
// returns the host and its public key.
func relayStartHost(t *testing.T, bootstrap []string, hostKey, relayKey string, appKey [32]byte, echoPort int) (*host.Host, [32]byte) {
	t.Helper()
	member, err := host.DefaultKeyPair(relayKey, appKey)
	if err != nil {
		t.Fatalf("the host's default key pair: %v", err)
	}
	d := newHDGoNodeWith(t, hyperdht.Config{Bootstrap: bootstrap, DefaultKeyPair: member, Ephemeral: true})
	hyperdht.ForceRelayForTest(t, d)

	doc, err := json.Marshal(map[string]any{
		"key":      hostKey,
		"relay":    relayKey,
		"services": map[string]any{"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echoPort), "kind": "tcp"}},
		"lan":      map[string]any{"enabled": false},
	})
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "host.json"), doc, 0o600); err != nil {
		t.Fatalf("write host.json: %v", err)
	}
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatalf("load host.json: %v", err)
	}
	h, err := host.New(cfg, appKey, host.Options{DHT: d})
	if err != nil {
		t.Fatalf("host.New: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	running := make(chan error, 1)
	go func() { running <- h.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-running:
			if err != nil {
				t.Errorf("host Run: %v", err)
			}
		case <-time.After(harnessStopTimeout):
			t.Errorf("host did not stop within %v of its context ending", harnessStopTimeout)
		}
	})

	derived, err := keys.Derive(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	var pub [32]byte
	copy(pub[:], derived.Host.Public().(ed25519.PublicKey))
	return h, pub
}

// relayAwaitAnnounced returns once a Go node of the testnet of bootstrap finds the announce of pk, so that the engine's
// lookup can find the host. The host's Run announces it on its server, in a goroutine, so one lookup may end before the
// announce lands: the lookup is repeated until it finds the announce or hdStartTimeout passes.
func relayAwaitAnnounced(t *testing.T, bootstrap []string, pk [32]byte) {
	t.Helper()
	probe := newHDGoNode(t, bootstrap)
	deadline := time.Now().Add(hdStartTimeout)
	for !goFinds(t, probe, pk) {
		if time.Now().After(deadline) {
			t.Fatalf("the announce of the host key %x was not found on the testnet within %v", pk, hdStartTimeout)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// relaySetKey gives the engine its relay key, through the engine's own relay request: the DHT is made with the member pair
// of the key, and the connect path then offers the relay. With standIn true the randomized stand-in is on, so the engine's
// policy offers the relay up front; with standIn false the engine's DHT is the default one, and the relay is reached only
// by the engine's retry after a failed punch (TestRelay_EngineRetriesThroughRelayAfterAFailedPunch).
func relaySetKey(t *testing.T, engine *enginePeer, relayKey string, appKey [32]byte, standIn bool) {
	t.Helper()
	reply := engine.call(t, map[string]any{
		"cmd":          "relay",
		"key":          relayKey,
		"appKey":       hex.EncodeToString(appKey[:]),
		"relayStandIn": standIn,
	}, harnessIOTimeout)
	if !reply.OK {
		t.Fatalf("the engine's relay key: %s %s", reply.Code, reply.Detail)
	}
}

// relayStartEngine starts the engine on the testnet of bootstrap, with relayKey set and the stand-in as standIn says.
func relayStartEngine(t *testing.T, bootstrap []string, relayKey string, appKey [32]byte, standIn bool) *enginePeer {
	t.Helper()
	engine := StartEngine(t, bootstrap)
	relaySetKey(t, engine, relayKey, appKey, standIn)
	return engine
}

// relayConnect has the engine connect to the host under the host's key, as the app does, and returns the reply.
func relayConnect(t *testing.T, engine *enginePeer, name, hostKey string, appKey [32]byte) peerLine {
	t.Helper()
	return engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   name,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   "127.0.0.1",
		"ports":  []any{},
	}, harnessConnectTimeout)
}

// relayAssertRandomizedNAT checks that the NAT stand-in is in force: the engine's status event reports a randomized NAT,
// which is what its relay policy reads before it offers the relay.
func relayAssertRandomizedNAT(t *testing.T, engine *enginePeer, name string) {
	t.Helper()
	reply := engine.call(t, map[string]any{"cmd": "status", "host": name}, harnessIOTimeout)
	if !reply.OK {
		t.Fatalf("status of %s: %s %s", name, reply.Code, reply.Detail)
	}
	for _, raw := range engine.events {
		var ev struct {
			Event string `json:"event"`
			Nat   struct {
				Randomized bool `json:"randomized"`
			} `json:"nat"`
		}
		if json.Unmarshal([]byte(raw), &ev) == nil && ev.Event == "status" && ev.Nat.Randomized {
			return
		}
	}
	t.Fatalf("the engine's status does not report a randomized NAT, so its relay policy offers no relay; events: %v", engine.events)
}

// relayEchoChunks sends want through the engine's connection conn, a chunk at a time, and checks each echo.
func relayEchoChunks(t *testing.T, engine *enginePeer, conn int, want []byte) {
	t.Helper()
	for off := 0; off < len(want); off += relayChunkBytes {
		end := min(off+relayChunkBytes, len(want))
		sent := engine.call(t, map[string]any{
			"cmd":  "send",
			"conn": conn,
			"data": base64.StdEncoding.EncodeToString(want[off:end]),
		}, harnessIOTimeout)
		if !sent.OK {
			t.Fatalf("send bytes %d to %d through the engine: %s %s", off, end, sent.Code, sent.Detail)
		}
		got, err := base64.StdEncoding.DecodeString(sent.Data)
		if err != nil {
			t.Fatalf("echo of bytes %d to %d is not base64: %v", off, end, err)
		}
		if !bytes.Equal(got, want[off:end]) {
			t.Fatalf("the echo of bytes %d to %d differs from the bytes sent", off, end)
		}
	}
}

// relayAwaitRelayedSession waits until the host lists exactly one session, on the relay route, with one open stream and
// at least n bytes each way, and returns it. The session carries no key and no target (host.Session).
func relayAwaitRelayedSession(t *testing.T, h *host.Host, n uint64) host.Session {
	t.Helper()
	deadline := time.Now().Add(relayAwaitTimeout)
	for {
		ss := h.Sessions()
		if len(ss) == 1 && ss[0].Route == "relay" && ss[0].Streams == 1 && ss[0].BytesIn >= n && ss[0].BytesOut >= n {
			return ss[0]
		}
		if time.Now().After(deadline) {
			t.Fatalf("the host did not list one relayed session with one stream and %d bytes each way within %v; last answer %+v",
				n, relayAwaitTimeout, ss)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// TestRelay_EngineEchoesOneMebibyteThroughRelay: the Go host, a holebridge relay and the JS app engine, all with the
// deployment's relay key. The engine connects to the host by its key and application key, and 1 MiB sent through the
// engine's local listener for the service comes back unchanged. The relay has paired a connection, and the host lists
// the session on the relay route.
func TestRelay_EngineEchoesOneMebibyteThroughRelay(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	relayKey := relayTestKey(t, appKey)
	relayer := relayStartServer(t, bootstrap, relayKey, appKey)
	echoPort := StartEchoTCP(t)
	h, hostPub := relayStartHost(t, bootstrap, hostKey, relayKey, appKey, echoPort)
	relayAwaitAnnounced(t, bootstrap, hostPub)
	engine := relayStartEngine(t, bootstrap, relayKey, appKey, true)

	const name = "home"
	reply := relayConnect(t, engine, name, hostKey, appKey)
	if !reply.OK {
		t.Fatalf("connect %s: %s %s; events: %v", name, reply.Code, reply.Detail, engine.events)
	}
	if reply.Route != "relay" {
		t.Fatalf("connect route is %q, want relay: the host's session came through the relay and says so in its handshake", reply.Route)
	}
	relayAssertRandomizedNAT(t, engine, name)
	port := servicePort(t, reply, "echo")
	open := engine.call(t, map[string]any{"cmd": "open", "port": port}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service on local port %d: %s", port, open.Detail)
	}

	payload := make([]byte, relayEchoBytes)
	if _, err := rand.Read(payload); err != nil {
		t.Fatalf("random payload: %v", err)
	}
	relayEchoChunks(t, engine, open.Conn, payload)

	pairings := relayer.Pairings()
	if pairings == 0 {
		t.Fatalf("the relay paired no connection, so the echo did not cross it")
	}
	s := relayAwaitRelayedSession(t, h, relayEchoBytes)
	t.Logf("the relay paired %d connection(s); the host lists one session on route %s with %d stream(s), %d bytes in and %d out",
		pairings, s.Route, s.Streams, s.BytesIn, s.BytesOut)

	closed := engine.call(t, map[string]any{"cmd": "close-conn", "conn": open.Conn}, harnessIOTimeout)
	if !closed.OK {
		t.Fatalf("close the connection: %s", closed.Detail)
	}
	gone := engine.call(t, map[string]any{"cmd": "close", "host": name}, harnessIOTimeout)
	if !gone.OK {
		t.Fatalf("close host %s: %s %s", name, gone.Code, gone.Detail)
	}
}

// TestRelay_EngineWithAnotherRelayKeyIsRefused: an engine whose relay key is not the deployment's cannot connect to the
// host, and the relay pairs nothing for it. The other key derives another relay server, which runs nowhere, so this shows
// that the engine cannot reach this relay under another key; the relay's member firewall (refusing a non-member key that
// dials this relay) is covered by internal/relay and internal/cli. The same engine and host then connect once the
// deployment's key is set, so the refusal is caused by the key and not by the host or the testnet. The host is forced off
// the direct path, so without the relay the connect could not succeed at all.
func TestRelay_EngineWithAnotherRelayKeyIsRefused(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	relayKey := relayTestKey(t, appKey)
	otherKey := keys.Generate()
	relayer := relayStartServer(t, bootstrap, relayKey, appKey)
	echoPort := StartEchoTCP(t)
	h, hostPub := relayStartHost(t, bootstrap, hostKey, relayKey, appKey, echoPort)
	relayAwaitAnnounced(t, bootstrap, hostPub)
	engine := relayStartEngine(t, bootstrap, otherKey, appKey, true)

	refused := relayConnect(t, engine, "home", hostKey, appKey)
	if refused.OK {
		t.Fatalf("connect with another relay key succeeded: the engine reached the host without this deployment's relay")
	}
	if refused.Code != "HB-LOOKUP-TIMEOUT" {
		t.Errorf("connect with another relay key failed with %s %s, want HB-LOOKUP-TIMEOUT", refused.Code, refused.Detail)
	}
	if n := relayer.Pairings(); n != 0 {
		t.Fatalf("the relay paired %d connections for the engine with another relay key, want 0", n)
	}
	if ss := h.Sessions(); len(ss) != 0 {
		t.Fatalf("the host lists %d sessions after the refused connect, want 0: %+v", len(ss), ss)
	}

	relaySetKey(t, engine, relayKey, appKey, true)
	control := relayConnect(t, engine, "home-again", hostKey, appKey)
	if !control.OK {
		t.Fatalf("control: connect with this deployment's relay key failed: %s %s; events: %v",
			control.Code, control.Detail, engine.events)
	}
	if n := relayer.Pairings(); n == 0 {
		t.Fatalf("control: the relay paired no connection for the engine with this deployment's relay key")
	}
}

// engineFailNextDial makes the engine's next dial fail with code, as a hole punch that fails does (fail-next-dial in
// interop/engine/engine-peer.js). A loopback testnet cannot make a punch fail, so the test stands in for one.
func engineFailNextDial(t *testing.T, engine *enginePeer, code string) {
	t.Helper()
	reply := engine.call(t, map[string]any{"cmd": "fail-next-dial", "code": code}, harnessIOTimeout)
	if !reply.OK {
		t.Fatalf("fail the next dial with %s: %s %s", code, reply.Code, reply.Detail)
	}
}

// relayStartRetryRig starts a holebridge relay, the forced Go host and an engine with relayKey and no NAT stand-in, and
// waits until the host's announce is on the testnet. The engine's DHT is the default one (not randomized), so its first
// dial offers no relay, and the relay is reached only by the engine's retry (lib/connect.js). It returns the relay, the
// host and the engine.
func relayStartRetryRig(t *testing.T, bootstrap []string, hostKey, relayKey string, appKey [32]byte) (*relay.Relay, *host.Host, *enginePeer) {
	t.Helper()
	relayer := relayStartServer(t, bootstrap, relayKey, appKey)
	echoPort := StartEchoTCP(t)
	h, hostPub := relayStartHost(t, bootstrap, hostKey, relayKey, appKey, echoPort)
	relayAwaitAnnounced(t, bootstrap, hostPub)
	engine := relayStartEngine(t, bootstrap, relayKey, appKey, false)
	return relayer, h, engine
}

// relayNoRetryTimeout bounds how long a connect whose only dial failed may take to report. Without a retry it reports
// after that dial and the engine's key derivation, far below the 60 s search (spec/ipc.md).
const relayNoRetryTimeout = 10 * time.Second

// TestRelay_EngineRetriesThroughRelayAfterAFailedPunch: the engine's first dial to the host fails with HOLEPUNCH_ABORTED
// (fail-next-dial stands in for a punch that fails on a loopback testnet). The engine retries once with the relay forced
// (lib/connect.js), so the connect succeeds, and 1 MiB echoes through the relay as in TestRelay_EngineEchoesOneMebibyteThroughRelay:
// the relay has paired a connection, and the host lists one session on the relay route.
func TestRelay_EngineRetriesThroughRelayAfterAFailedPunch(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	relayKey := relayTestKey(t, appKey)
	relayer, h, engine := relayStartRetryRig(t, bootstrap, hostKey, relayKey, appKey)
	engineFailNextDial(t, engine, "HOLEPUNCH_ABORTED")

	const name = "home"
	reply := relayConnect(t, engine, name, hostKey, appKey)
	if !reply.OK {
		t.Fatalf("connect %s after a failed first dial: %s %s; events: %v", name, reply.Code, reply.Detail, engine.events)
	}
	if reply.Route != "relay" {
		t.Fatalf("connect route is %q, want relay: the retried dial came through the relay and the host's handshake says so", reply.Route)
	}
	port := servicePort(t, reply, "echo")
	open := engine.call(t, map[string]any{"cmd": "open", "port": port}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service on local port %d: %s", port, open.Detail)
	}

	payload := make([]byte, relayEchoBytes)
	if _, err := rand.Read(payload); err != nil {
		t.Fatalf("random payload: %v", err)
	}
	relayEchoChunks(t, engine, open.Conn, payload)

	pairings := relayer.Pairings()
	if pairings == 0 {
		t.Fatalf("the relay paired no connection, so the retried dial did not go through the relay")
	}
	s := relayAwaitRelayedSession(t, h, relayEchoBytes)
	t.Logf("the relay paired %d connection(s); the host lists one session on route %s with %d stream(s), %d bytes in and %d out",
		pairings, s.Route, s.Streams, s.BytesIn, s.BytesOut)

	closed := engine.call(t, map[string]any{"cmd": "close-conn", "conn": open.Conn}, harnessIOTimeout)
	if !closed.OK {
		t.Fatalf("close the connection: %s", closed.Detail)
	}
	gone := engine.call(t, map[string]any{"cmd": "close", "host": name}, harnessIOTimeout)
	if !gone.OK {
		t.Fatalf("close host %s: %s %s", name, gone.Code, gone.Detail)
	}
}

// TestRelay_EngineDoesNotRetryAfterAnotherFailure: a first dial that fails with PEER_NOT_FOUND is not retried, because
// that code is not a punch failure (lib/relay.js). The connect reports HB-LOOKUP-TIMEOUT within relayNoRetryTimeout, the
// relay pairs nothing and the host lists no session.
func TestRelay_EngineDoesNotRetryAfterAnotherFailure(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	relayKey := relayTestKey(t, appKey)
	relayer, h, engine := relayStartRetryRig(t, bootstrap, hostKey, relayKey, appKey)
	engineFailNextDial(t, engine, "PEER_NOT_FOUND")

	started := time.Now()
	reply := relayConnect(t, engine, "home", hostKey, appKey)
	elapsed := time.Since(started)
	if reply.OK {
		t.Fatalf("connect succeeded although its only dial failed: the engine retried after a code that is not a punch failure")
	}
	if reply.Code != "HB-LOOKUP-TIMEOUT" {
		t.Errorf("connect failed with %s %s, want HB-LOOKUP-TIMEOUT", reply.Code, reply.Detail)
	}
	t.Logf("the connect reported %s after %v", reply.Code, elapsed.Round(time.Millisecond))
	if elapsed > relayNoRetryTimeout {
		t.Errorf("connect reported after %v, want within %v: it should not wait out a search", elapsed, relayNoRetryTimeout)
	}
	if n := relayer.Pairings(); n != 0 {
		t.Fatalf("the relay paired %d connections, want 0", n)
	}
	if ss := h.Sessions(); len(ss) != 0 {
		t.Fatalf("the host lists %d sessions, want 0: %+v", len(ss), ss)
	}
}
