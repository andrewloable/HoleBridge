// Stream resume across a dropped session, between the Go host and the app engine (docs/architecture.md, "Sessions and
// reconnects"). The host runs in this process, on a Go HyperDHT node that joins the testnet, because the grace period
// is read from the host's clock and the holebridge binary has no test clock. The engine is the one engine-peer.js runs
// under bare, as in harness_test.go. The engine's transport is ended by the drop-transport command, which leaves its
// streams open; the engine then reconnects and reattaches them by itself.
//
// Two tests: a 50 MB transfer through the echo service survives a drop (both ends hash the same bytes), and a stream
// whose drop lasts longer than the host's grace period is closed. The grace test moves the host's clock past the
// grace period instead of waiting a minute. The engine's own reattach is what ends the stream.
package interop

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host"
	"github.com/andrewloable/HoleBridge/pears/hyperdht"
)

const (
	resumeTransferBytes = 50 << 20         // the transfer of the drop test: sent through the engine to the echo service and back
	resumeDropAfter     = 20 << 20         // the transport is dropped once this many bytes have come back
	resumeTransferWait  = 90 * time.Second // bounds the whole transfer, so a stall fails instead of hanging
	resumeEventWait     = 10 * time.Second // how long the host may take to log what the test waits for
	resumeGraceOver     = 61 * time.Second // how far the host's clock moves in the grace test: past the 60 s grace period
	resumeEndWait       = 30 * time.Second // the engine reconnects within about a second; a stream the host refuses ends within this
)

// resumeClock is the host's clock in the resume tests (host.Options.Clock). The host reads its grace period from it when
// a reattach arrives, so moving it forward ends the grace period.
type resumeClock struct {
	mu  sync.Mutex
	now time.Time
}

func newResumeClock() *resumeClock {
	return &resumeClock{now: time.Now()}
}

func (c *resumeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *resumeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

// resumeEvents is the host's log, as the resume tests need it: it sends a line for the two messages they wait for. The
// host logs "listening" once its server listens, and "session ended" at debug level when a connection's session returns.
// By then a session whose transport died has detached, so its streams wait for a reattach. The log text is not kept.
type resumeEvents struct {
	ch chan string
}

func (e *resumeEvents) Write(p []byte) (int, error) {
	for _, name := range []string{"listening", "session ended"} {
		if bytes.Contains(p, []byte(`"msg":"`+name+`"`)) {
			select {
			case e.ch <- name:
			default:
			}
		}
	}
	return len(p), nil
}

// resumeHost is the in-process host of a resume test.
type resumeHost struct {
	events *resumeEvents
}

// startResumeHost runs the host of internal/host in this process, under the key of hostJSON and appKey, on a Go HyperDHT
// node that joins the testnet of bootstrap. clock is the host's clock, or nil for the real one. The host is stopped when
// the test ends. It returns once the host logs "listening".
func startResumeHost(t *testing.T, bootstrap []string, hostJSON string, appKey [32]byte, clock *resumeClock) *resumeHost {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "host.json"), []byte(hostJSON), 0o600); err != nil {
		t.Fatalf("write host.json: %v", err)
	}
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatalf("load host.json: %v", err)
	}
	kp, err := host.DefaultKeyPair(cfg.Relay, appKey)
	if err != nil {
		t.Fatalf("host key pair: %v", err)
	}
	// newHDGoNodeWith closes the node when the test ends, after the host below has stopped (cleanups run last in first out).
	dht := newHDGoNodeWith(t, hyperdht.Config{Bootstrap: bootstrap, DefaultKeyPair: kp})
	events := &resumeEvents{ch: make(chan string, 16)}
	opts := host.Options{
		DHT: dht,
		Log: slog.New(slog.NewJSONHandler(events, &slog.HandlerOptions{Level: slog.LevelDebug})),
	}
	if clock != nil {
		opts.Clock = clock.Now
	}
	h, err := host.New(cfg, appKey, opts)
	if err != nil {
		t.Fatalf("host.New: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.Run(ctx) }()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	rh := &resumeHost{events: events}
	rh.waitEvent(t, "listening")
	return rh
}

// waitEvent waits until the host logs name, and fails the test when it does not within resumeEventWait.
func (h *resumeHost) waitEvent(t *testing.T, name string) {
	t.Helper()
	deadline := time.After(resumeEventWait)
	for {
		select {
		case got := <-h.events.ch:
			if got == name {
				return
			}
		case <-deadline:
			t.Fatalf("the host did not log %q within %v", name, resumeEventWait)
		}
	}
}

// resumeConnect has the engine connect to the host of hostKey, and returns the local port of its echo service.
func resumeConnect(t *testing.T, engine *enginePeer, hostKey string, appKey [32]byte) int {
	t.Helper()
	reply := engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   "home",
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   "127.0.0.1",
		"ports":  []any{},
	}, harnessConnectTimeout)
	if !reply.OK {
		t.Fatalf("connect home: %s %s; events: %v", reply.Code, reply.Detail, engine.events)
	}
	return servicePort(t, reply, "echo")
}

// resumeDrop ends the engine's transport to the host, with its streams left open.
func resumeDrop(t *testing.T, engine *enginePeer) {
	t.Helper()
	reply := engine.call(t, map[string]any{"cmd": "drop-transport"}, harnessIOTimeout)
	if !reply.OK {
		t.Fatalf("drop the engine's transport: %s %s", reply.Code, reply.Detail)
	}
}

// resumeDial opens a TCP connection to the engine's local port for the echo service. The connection is closed when the
// test ends.
func resumeDial(t *testing.T, port int) net.Conn {
	t.Helper()
	c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), harnessIOTimeout)
	if err != nil {
		t.Fatalf("dial the engine's port %d for the echo service: %v", port, err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// resumeSessionUps returns the 'session' events the engine sent, in order, as their up flags. The engine's events are
// read while a command waits for its reply, so a test that wants the events after a drop makes one more call.
func resumeSessionUps(t *testing.T, engine *enginePeer) []bool {
	t.Helper()
	var ups []bool
	for _, raw := range engine.events {
		var ev struct {
			Event string `json:"event"`
			Up    bool   `json:"up"`
		}
		if err := json.Unmarshal([]byte(raw), &ev); err != nil {
			t.Fatalf("engine event is not JSON: %q", raw)
		}
		if ev.Event == "session" {
			ups = append(ups, ev.Up)
		}
	}
	return ups
}

// resumeDownThenUp reports whether the session flags have a down followed later by an up: the engine lost its session and
// got a new one.
func resumeDownThenUp(ups []bool) bool {
	down := false
	for _, up := range ups {
		if !up {
			down = true
		} else if down {
			return true
		}
	}
	return false
}

// TestResumeSurvivesADroppedConnection: 50 MB go from the test to the echo service through the engine, and back. The
// engine's transport is dropped after 20 MB have come back. The engine reconnects and reattaches the stream, the transfer
// finishes on the same local socket, and the SHA-256 of the bytes that came back equals that of the bytes sent.
func TestResumeSurvivesADroppedConnection(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	host := startResumeHost(t, bootstrap, harnessHostJSON(t, hostKey, echoPort), appKey, nil)
	engine := StartEngine(t, bootstrap)
	port := resumeConnect(t, engine, hostKey, appKey)
	local := resumeDial(t, port)

	payload := make([]byte, resumeTransferBytes)
	if _, err := rand.Read(payload); err != nil {
		t.Fatalf("random payload: %v", err)
	}
	want := sha256.Sum256(payload)

	local.SetDeadline(time.Now().Add(resumeTransferWait))
	written := make(chan error, 1)
	go func() {
		_, err := local.Write(payload)
		written <- err
	}()

	back := sha256.New()
	buf := make([]byte, 64<<10)
	received := 0
	dropped := false
	for received < len(payload) {
		n, err := local.Read(buf)
		back.Write(buf[:n])
		received += n
		if err != nil {
			t.Fatalf("read the echo after %d of %d bytes: %v", received, len(payload), err)
		}
		if !dropped && received >= resumeDropAfter {
			dropped = true
			resumeDrop(t, engine)
		}
	}
	if err := <-written; err != nil {
		t.Fatalf("write %d bytes: %v", len(payload), err)
	}
	if !bytes.Equal(back.Sum(nil), want[:]) {
		t.Fatalf("the %d bytes that came back differ from the %d sent (SHA-256 mismatch)", received, len(payload))
	}
	host.waitEvent(t, "session ended") // the host saw the transport die: that session's streams waited for the reattach

	local.Close()
	if closed := engine.call(t, map[string]any{"cmd": "close", "host": "home"}, harnessIOTimeout); !closed.OK {
		t.Fatalf("close host home: %s %s", closed.Code, closed.Detail)
	}
	if ups := resumeSessionUps(t, engine); !resumeDownThenUp(ups) {
		t.Fatalf("the engine's session events are %v: no session came back after the drop", ups)
	}
}

// resumeEcho writes msg to the echo service through local and fails the test unless the same bytes come back within
// resumeEndWait.
func resumeEcho(t *testing.T, local net.Conn, msg []byte) {
	t.Helper()
	local.SetDeadline(time.Now().Add(resumeEndWait))
	if _, err := local.Write(msg); err != nil {
		t.Fatalf("write %q: %v", msg, err)
	}
	got := make([]byte, len(msg))
	if _, err := io.ReadFull(local, got); err != nil || !bytes.Equal(got, msg) {
		t.Fatalf("echo of %q = %q, %v", msg, got, err)
	}
}

// TestResumeClosesAStreamDroppedPastGrace: a stream echoes before the drop. A first drop, inside the grace period, is the
// control: the engine reconnects, reattaches the stream, and it echoes again. A second drop lasts past the 60 s grace
// period, because the host's clock is moved past it before the engine reconnects. The engine reconnects and reattaches
// the stream, the host refuses the reattach because the grace period is over, and the stream closes: the local socket
// ends, and nothing echoes. The control shows the close comes from the grace period and not from the drop itself.
func TestResumeClosesAStreamDroppedPastGrace(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	clock := newResumeClock()
	host := startResumeHost(t, bootstrap, harnessHostJSON(t, hostKey, echoPort), appKey, clock)
	engine := StartEngine(t, bootstrap)
	port := resumeConnect(t, engine, hostKey, appKey)
	local := resumeDial(t, port)

	resumeEcho(t, local, []byte("before the drop"))

	resumeDrop(t, engine)
	host.waitEvent(t, "session ended") // the host detached the session: the stream waits for a reattach
	resumeEcho(t, local, []byte("within the grace period"))

	resumeDrop(t, engine)
	host.waitEvent(t, "session ended") // detached again, and the grace period starts at the host clock's now
	clock.Advance(resumeGraceOver)

	// The engine reconnects and reattaches the stream. The host refuses the reattach, so the stream ends: the local
	// socket is closed, and nothing comes back.
	local.SetDeadline(time.Now().Add(resumeEndWait))
	local.Write([]byte("after the drop")) // may fail once the stream has closed, which is the outcome under test
	echo := make([]byte, 64)
	n, err := local.Read(echo)
	if err == nil {
		t.Fatalf("the stream came back after its grace period: %d bytes echoed: %q", n, echo[:n])
	}
	if errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the stream stayed open for %v after the grace period: the engine did not end it", resumeEndWait)
	}

	if closed := engine.call(t, map[string]any{"cmd": "close", "host": "home"}, harnessIOTimeout); !closed.OK {
		t.Fatalf("close host home: %s %s", closed.Code, closed.Detail)
	}
	if ups := resumeSessionUps(t, engine); !resumeDownThenUp(ups) {
		t.Fatalf("the engine's session events are %v: the engine did not reconnect after the drop", ups)
	}
}
