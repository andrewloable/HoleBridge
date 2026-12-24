// Log-scanning tests for the holebridge binary, run as child processes (HoleBridge-z4s.1, the process-level half; the
// in-process half is internal/logcheck/logcheck_test.go). A holebridge host, relay or share runs at --log-level debug,
// the app engine (interop/engine/engine-peer.js) talks to the host, and the test asserts that no line the process wrote,
// on stdout or stderr, holds a secret of the flow in any encoding: the normalized key, dashed, hex and base64 (see
// internal/logcheck). The payload marker and bytes must never appear either.
//
// Two things are not secret-checked here, and why. A share's key is made by the share command itself, so the test does
// not know it: the share test checks that no key block is printed to a pipe, and that the application key and every
// link shape are absent. The key-derivation material of a share is therefore not in the scan. The host's stdout is
// checked whole: the host prints no key on a pipe (cxy.4, printBanner).
//
// Every test here has a name that starts with TestLogCheck_, so `CGO_ENABLED=0 go test ./interop/ -run LogCheck` runs them.
// The tests do not add a TestMain: they use the holebridge binary the harness builds (hostBinary) and the harness helpers.
package interop

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/logcheck"
)

const (
	logCheckRunWait  = 3 * time.Minute  // a holebridge command that runs to its end (relay --new-key, relay check) may take this long
	logCheckStopWait = 20 * time.Second // after an interrupt, before a child is killed
	logCheckLineWait = 60 * time.Second // a child prints its ready line (the relay's public key, the share's banner) within this
)

// debugGlobals are the global options the logged processes run with: every line they write, at any level, reaches stderr.
var debugGlobals = []string{"--log-level", "debug"}

// firstClause returns the text of err up to its first colon. The harness appends the host's output after that colon, and a
// failure must not repeat that output, since the output is what the test checks.
func firstClause(err error) string {
	s := err.Error()
	if i := strings.Index(s, ":"); i >= 0 {
		return s[:i]
	}
	return s
}

// startDebugHost starts the holebridge host on hostJSON at debug level, as StartHost does, and returns once its banner
// has printed. A failure names the step and nothing else.
func startDebugHost(t *testing.T, bootstrap []string, hostJSON string, appKey [32]byte) *hostProc {
	t.Helper()
	h, err := startHostProcWith(t, debugGlobals, bootstrap, hostJSON, appKey)
	if err != nil {
		t.Fatalf("the debug host did not start: %s", firstClause(err))
	}
	return h
}

// startDebugLANHost starts the host with its LAN route on free ports, at debug level, the way startLANHost does. It picks
// the ports again when another program took one of them between the pick and the bind.
func startDebugLANHost(t *testing.T, bootstrap []string, hostKey string, appKey [32]byte, echoPort int) (*hostProc, lanPorts) {
	t.Helper()
	for attempt := 1; ; attempt++ {
		ports := lanFreePorts(t)
		h, err := startHostProcWith(t, debugGlobals, bootstrap, lanHostJSON(t, hostKey, echoPort, ports, nil), appKey)
		if err == nil {
			return h, ports
		}
		if !strings.Contains(err.Error(), "HB-LAN-PORT-IN-USE") || attempt == lanStartAttempts {
			t.Fatalf("the debug LAN host did not start: %s", firstClause(err))
		}
	}
}

// waitForLogLine waits until the host's stderr holds want. It fails the test after wait, without printing the stderr.
func waitForLogLine(t *testing.T, h *hostProc, want string, wait time.Duration) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !strings.Contains(h.stderr.String(), want) {
		if time.Now().After(deadline) {
			t.Fatalf("the host's log has no %q line within %v", want, wait)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// assertHostOutput checks the host's stdout and stderr, which are complete once h has stopped, against every secret. It
// first checks that the stderr holds a listening line, so that an empty capture cannot pass.
func assertHostOutput(t *testing.T, h *hostProc, secrets ...logcheck.Secret) {
	t.Helper()
	stderr := h.stderr.String()
	if !strings.Contains(stderr, "msg=listening") {
		t.Fatalf("the host's stderr holds no listening line: the debug log was not captured")
	}
	logcheck.Assert(t, "host stdout", h.out.text(), secrets...)
	logcheck.Assert(t, "host stderr", stderr, secrets...)
}

// hostFlowSecrets returns the secrets of a flow with the test host key and application key, and the marker and payload
// the flow carries.
func hostFlowSecrets(t *testing.T, hostKey string, appKey [32]byte, marker string, payload []byte) []logcheck.Secret {
	t.Helper()
	secrets, err := logcheck.HostSecrets(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	return append(secrets,
		logcheck.Text("payload marker", marker),
		logcheck.Bytes("payload bytes", payload),
	)
}

// newPayload returns a marker and a payload that starts with it: the marker is text, the payload is bytes.
func newPayload(t *testing.T, size int) (string, []byte) {
	t.Helper()
	marker := "logcheck-payload-" + hex.EncodeToString(randomBytes(t, 12))
	return marker, append([]byte(marker), randomBytes(t, size)...)
}

// logCheckDNSName is the name in the DNS query of the UDP leg. It is a test value; the scan looks for it in every form.
const logCheckDNSName = "logcheck-dns.example.test"

// logCheckDNSQuery returns a DNS query for logCheckDNSName, type A and class IN, in wire format (RFC 1035).
func logCheckDNSQuery(id uint16) []byte {
	b := []byte{byte(id >> 8), byte(id), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0}
	for _, label := range strings.Split(logCheckDNSName, ".") {
		b = append(b, byte(len(label)))
		b = append(b, label...)
	}
	return append(b, 0, 0, 1, 0, 1)
}

// logCheckHostJSON is the host.json of the session test: a TCP echo service, and a UDP service on udpPort that carries
// the DNS query, with the LAN route off.
func logCheckHostJSON(t *testing.T, hostKey string, echoPort, udpPort int) string {
	t.Helper()
	b, err := json.Marshal(map[string]any{
		"key": hostKey,
		"services": map[string]any{
			"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echoPort), "kind": "tcp"},
			"dns":  map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", udpPort), "kind": "udp"},
		},
		"lan": map[string]any{"enabled": false},
	})
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	return string(b)
}

// TestLogCheck_HostProcessLogsNoSecretOnASession: the holebridge host runs at debug level with a TCP echo service and a UDP
// service. The app engine connects by the host key and the application key, a stream carries a payload with a marker
// through the host and back, and a DNS query goes through the UDP service and comes back. Once the engine closes the session
// and the host stops, its stdout and stderr hold no secret of the flow: not the keys, not the payload, not the forwarded
// DNS name.
func TestLogCheck_HostProcessLogsNoSecretOnASession(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	echoPort := StartEchoTCP(t)
	udp := startUDPTarget(t)
	h := startDebugHost(t, bootstrap, logCheckHostJSON(t, hostKey, echoPort, udp.port), appKey)
	engine := StartEngine(t, bootstrap)

	reply := udpConnect(t, engine, hostKey, appKey, nil, "direct")
	open := engine.call(t, map[string]any{"cmd": "open", "port": servicePort(t, reply, "echo")}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service: %s", open.Code)
	}
	marker, payload := newPayload(t, 4096)
	sent := engine.call(t, map[string]any{
		"cmd":  "send",
		"conn": open.Conn,
		"data": base64.StdEncoding.EncodeToString(payload),
	}, harnessIOTimeout)
	if !sent.OK {
		t.Fatalf("send %d bytes through the engine: %s", len(payload), sent.Code)
	}
	if echoed, err := base64.StdEncoding.DecodeString(sent.Data); err != nil || !bytes.Equal(echoed, payload) {
		t.Fatalf("the echo of %d bytes differs from the payload", len(payload))
	}

	query := logCheckDNSQuery(0x1d2e)
	udpSendUntil(t, engine, servicePort(t, reply, "dns"), query, sameBytes(query))

	if closed := engine.call(t, map[string]any{"cmd": "close-conn", "conn": open.Conn}, harnessIOTimeout); !closed.OK {
		t.Fatalf("close the connection: %s", closed.Code)
	}
	if gone := engine.call(t, map[string]any{"cmd": "close", "host": udpHost}, harnessIOTimeout); !gone.OK {
		t.Fatalf("close the session: %s", gone.Code)
	}

	h.stop()
	secrets := hostFlowSecrets(t, hostKey, appKey, marker, payload)
	secrets = append(secrets,
		logcheck.Bytes("DNS query", query),
		logcheck.Text("forwarded DNS name", logCheckDNSName),
	)
	assertHostOutput(t, h, secrets...)
}

// TestLogCheck_LANHostProcessLogsNoSecretOnALANSession: the host runs at debug level with its LAN route on. The engine
// finds it on the loopback and connects over the LAN, a stream carries the payload with its marker, and then five
// connections from one address send no key: the fifth is refused at accept and the host logs the refusal. The host's
// output holds no secret of the flow, the LAN key included.
func TestLogCheck_LANHostProcessLogsNoSecretOnALANSession(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, hostKey := harnessKeys(t)
	echoPort := StartEchoTCP(t)
	h, ports := startDebugLANHost(t, bootstrap, hostKey, appKey, echoPort)
	engine := StartEngine(t, bootstrap)
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s", loop.Code)
	}

	const name = "lan-home"
	reply := engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   name,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   lanLoopback,
		"ports":  []any{},
		"lan":    lanConnectBlock(ports),
	}, harnessConnectTimeout)
	if !reply.OK {
		t.Fatalf("connect %s over the LAN: %s", name, reply.Code)
	}
	if reply.Route != "lan" {
		t.Fatalf("connect route is %q, want lan", reply.Route)
	}
	open := engine.call(t, map[string]any{"cmd": "open", "port": servicePort(t, reply, "echo")}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service: %s", open.Code)
	}
	marker, payload := newPayload(t, 4096)
	sent := engine.call(t, map[string]any{
		"cmd":  "send",
		"conn": open.Conn,
		"data": base64.StdEncoding.EncodeToString(payload),
	}, harnessIOTimeout)
	if !sent.OK || !bytes.Equal(unb64(t, sent.Data), payload) {
		t.Fatalf("the LAN echo of %d bytes differs from the payload or failed: %s", len(payload), sent.Code)
	}

	for i := 0; i < lanPerIPLimit; i++ {
		lanDial(t, ports.tcp)
	}
	fifth := lanDial(t, ports.tcp)
	if err := lanRead(t, fifth, lanRefusedWait); lanTimedOut(err) || err == nil {
		t.Fatalf("the fifth unauthenticated connection is still open, want it refused at accept")
	}
	waitForLogLine(t, h, `msg="LAN connection refused at accept"`, lanLogWait)

	h.stop()
	assertHostOutput(t, h, hostFlowSecrets(t, hostKey, appKey, marker, payload)...)
}

// holebridgeChild is a holebridge process that runs until it is interrupted: a relay, or a share. Its stdout and stderr
// are kept whole, for the scan.
type holebridgeChild struct {
	cmd      *exec.Cmd
	out      *syncBuffer
	errb     *syncBuffer
	exited   chan struct{} // closed when the process has exited and its output is drained
	stopOnce sync.Once
}

// startHolebridge starts holebridge with args and env added to the environment. It is stopped when the test ends.
func startHolebridge(t *testing.T, env []string, args ...string) *holebridgeChild {
	t.Helper()
	cmd := exec.Command(hostBinary(t), args...)
	cmd.Env = append(os.Environ(), env...)
	c := &holebridgeChild{cmd: cmd, out: &syncBuffer{}, errb: &syncBuffer{}, exited: make(chan struct{})}
	cmd.Stdout = c.out
	cmd.Stderr = c.errb
	if err := cmd.Start(); err != nil {
		t.Fatalf("start holebridge: %v", err)
	}
	go func() {
		cmd.Wait()
		close(c.exited)
	}()
	t.Cleanup(c.stop)
	return c
}

// awaitStdout waits until the child's stdout holds want, and fails the test when the child exits first or wait passes. The
// failure prints the wanted text, which is a fixed label of the command, and no output.
func (c *holebridgeChild) awaitStdout(t *testing.T, want string, wait time.Duration) {
	t.Helper()
	deadline := time.After(wait)
	for !strings.Contains(c.out.String(), want) {
		select {
		case <-c.exited:
			t.Fatalf("the child exited before it printed its %q line", want)
		case <-deadline:
			t.Fatalf("the child printed no %q line within %v", want, wait)
		case <-time.After(20 * time.Millisecond):
		}
	}
}

// stop interrupts the child, waits for it to exit (killing it after logCheckStopWait), and is safe to call twice.
func (c *holebridgeChild) stop() {
	c.stopOnce.Do(func() {
		if err := c.cmd.Process.Signal(os.Interrupt); err != nil {
			c.cmd.Process.Kill()
		}
		select {
		case <-c.exited:
		case <-time.After(logCheckStopWait):
			c.cmd.Process.Kill()
			<-c.exited
		}
	})
}

// commandResult is what a holebridge command wrote, and the code it exited with.
type commandResult struct {
	code   int
	stdout string
	stderr string
}

// runHolebridge runs holebridge with args and env added to the environment, to its end, and returns what it wrote. A run
// that takes longer than logCheckRunWait is killed and fails the test. The arguments are not printed.
func runHolebridge(t *testing.T, env []string, args ...string) commandResult {
	t.Helper()
	cmd := exec.Command(hostBinary(t), args...)
	cmd.Env = append(os.Environ(), env...)
	out, errb := &syncBuffer{}, &syncBuffer{}
	cmd.Stdout = out
	cmd.Stderr = errb
	if err := cmd.Start(); err != nil {
		t.Fatalf("start holebridge: %v", err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		code := 0
		if err != nil {
			var exitErr *exec.ExitError
			if !errors.As(err, &exitErr) {
				t.Fatalf("holebridge did not run: %v", err)
			}
			code = exitErr.ExitCode()
		}
		return commandResult{code: code, stdout: out.String(), stderr: errb.String()}
	case <-time.After(logCheckRunWait):
		cmd.Process.Kill()
		<-done
		t.Fatalf("holebridge did not exit within %v", logCheckRunWait)
	}
	return commandResult{}
}

// TestLogCheck_RelayAndRelayCheckProcessesLogNoSecret: holebridge relay --new-key writes the relay key. A relay runs at
// debug level as a child process, and holebridge relay check, also a child process, dials it as the member and as a
// stranger. The member is admitted, the stranger is refused, and neither the relay's nor the check's output holds a secret
// of the relay key or of the application key.
func TestLogCheck_RelayAndRelayCheckProcessesLogNoSecret(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, _ := harnessKeys(t)
	dir := t.TempDir()
	if err := config.SaveAppKey(dir, appKey); err != nil {
		t.Fatalf("write app.key: %v", err)
	}
	env := []string{"HOLEBRIDGE_BOOTSTRAP=" + strings.Join(bootstrap, ",")}
	nodes := strings.Join(bootstrap, ",")
	relayFile := filepath.Join(dir, "relay.key")

	created := runHolebridge(t, env, "--config", dir, "relay", "--new-key")
	if created.code != 0 {
		t.Fatalf("relay --new-key exited %d, want 0", created.code)
	}
	raw, err := os.ReadFile(relayFile)
	if err != nil {
		t.Fatalf("read relay.key: %v", err)
	}
	relayKey, err := keys.Normalize(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatalf("relay.key holds no relay key: %v", err)
	}
	relaySecrets, err := logcheck.RelaySecrets(relayKey, appKey)
	if err != nil {
		t.Fatalf("derive the relay key: %v", err)
	}
	secrets := append(relaySecrets, logcheck.Bytes("application key", appKey[:]))

	relay := startHolebridge(t, env, append(debugGlobals, "--config", dir, "relay")...)
	relay.awaitStdout(t, "Relay public key ", logCheckLineWait)

	var check commandResult
	deadline := time.Now().Add(logCheckLineWait)
	for {
		check = runHolebridge(t, env, append(debugGlobals, "--config", dir, "relay", "check", relayFile, "--bootstrap", nodes)...)
		if check.code == 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(time.Second)
	}
	if check.code != 0 {
		t.Fatalf("relay check exited %d, want 0 with the member admitted and the stranger refused", check.code)
	}
	if !strings.Contains(check.stdout, "member: admitted") || !strings.Contains(check.stdout, "stranger: refused") {
		t.Fatalf("relay check did not report the member admitted and the stranger refused")
	}
	relay.stop()

	// The designed line is removed by exact match, so a secret appended to it is still scanned.
	logcheck.Assert(t, "relay --new-key stdout", logcheck.Without(created.stdout,
		logcheck.Lines("Relay key: "+keys.Format(relayKey)+" (saved to "+relayFile+", mode 0600)")), secrets...)
	logcheck.Assert(t, "relay stdout", relay.out.String(), secrets...)
	logcheck.Assert(t, "relay stderr", relay.errb.String(), secrets...)
	logcheck.Assert(t, "relay check stdout", check.stdout, secrets...)
	logcheck.Assert(t, "relay check stderr", check.stderr, secrets...)
	if !strings.Contains(relay.out.String(), "Relay public key ") {
		t.Fatalf("the relay printed no public key line: the relay did not run")
	}
}

// TestLogCheck_ShareProcessLogsNoSecret: holebridge share runs at debug level as a child process, on a pipe rather than a
// terminal. It must print no key block: no Key line and no key link. Its output holds no application key, and its
// stderr holds nothing that the scan finds. The share's own temporary key is made by the command and is not known to the
// test (see the package comment).
func TestLogCheck_ShareProcessLogsNoSecret(t *testing.T) {
	bootstrap := StartTestnet(t)
	appKey, _ := harnessKeys(t)
	dir := t.TempDir()
	if err := config.SaveAppKey(dir, appKey); err != nil {
		t.Fatalf("write app.key: %v", err)
	}
	echoPort := StartEchoTCP(t)
	env := []string{"HOLEBRIDGE_BOOTSTRAP=" + strings.Join(bootstrap, ",")}

	share := startHolebridge(t, env, append(debugGlobals, "--config", dir, "share",
		fmt.Sprintf("127.0.0.1:%d", echoPort), "--name", "echo")...)
	share.awaitStdout(t, "Sharing ", logCheckLineWait)
	share.stop()

	stdout := share.out.String()
	if strings.Contains(stdout, "https://holebridge.loable.tech/k#") {
		t.Fatalf("share printed a key link to a pipe")
	}
	for _, line := range strings.Split(stdout, "\n") {
		if strings.HasPrefix(line, "Key: ") {
			t.Fatalf("share printed a Key line to a pipe")
		}
	}
	if !strings.Contains(stdout, "The key, QR code and link are not shown") {
		t.Fatalf("share printed no hint in place of the key block")
	}
	secrets := []logcheck.Secret{logcheck.Bytes("application key", appKey[:])}
	logcheck.Assert(t, "share stdout", stdout, secrets...)
	logcheck.Assert(t, "share stderr", share.errb.String(), secrets...)
	if strings.Contains(share.errb.String(), "https://holebridge.loable.tech/k#") {
		t.Fatalf("share wrote a key link to stderr")
	}
}
