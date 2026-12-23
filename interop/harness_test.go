// Harness for the Go host and the app engine: the holebridge binary (built from cmd/holebridge) runs as a child process
// on a JS HyperDHT testnet, and the app engine modules (app/engine/lib, through interop/engine/engine-peer.js under
// bare) run as another child process, driven over stdio. The engine connects to the host by its key and application
// key, exactly as the app does, and the test checks the bytes that come back. The JS testnet is started by
// interop/js/hyperdht-peer.js, as hyperdht_test.go does; the helpers that process uses (jsNode, syncBuffer) are shared.
//
// Prerequisites, each checked when a test starts: node and interop/js/node_modules (npm ci there), and app/engine's
// node_modules with bare (npm ci in app/engine). A missing prerequisite skips the test, or fails it when CI is set
// (skipInterop). The application key is the test value in spec/vectors/key-derivation.json; the key is never on a
// command line or in the environment: the host reads it from app.key in its config directory, and the engine gets it
// inside a connect command on its stdin, as the app sends it inside an IPC frame.
package interop

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/testvec"
)

const (
	harnessBannerTimeout  = 60 * time.Second  // the host prints its banner once its control socket answers
	harnessReadyTimeout   = 30 * time.Second  // the engine peer prints its ready line once it is built
	harnessConnectTimeout = 120 * time.Second // a connect replies when a route is chosen, up to 60 s of search
	harnessIOTimeout      = 60 * time.Second  // a send or a close, once connected
	harnessStopTimeout    = 10 * time.Second  // after the host is interrupted, before it is killed
	harnessPayloadBytes   = 1024              // the echo smoke test sends this many random bytes
)

// hostBinDir is the directory the test binary built cmd/holebridge into. TestMain removes it when the run ends.
var (
	hostBinOnce sync.Once
	hostBinDir  string
	hostBinPath string
	hostBinErr  error
)

// TestMain removes the directory that hostBinary built the holebridge binary into, once every test has run.
func TestMain(m *testing.M) {
	code := m.Run()
	if hostBinDir != "" {
		os.RemoveAll(hostBinDir)
	}
	os.Exit(code)
}

// hostBinary returns the path of the holebridge binary, building it on the first call with CGO_ENABLED=0 (the same
// build as the release). Later calls reuse that build.
func hostBinary(t *testing.T) string {
	t.Helper()
	hostBinOnce.Do(func() {
		dir, err := os.MkdirTemp("", "hbbin")
		if err != nil {
			hostBinErr = fmt.Errorf("make the directory for the holebridge binary: %w", err)
			return
		}
		hostBinDir = dir
		name := "holebridge"
		if runtime.GOOS == "windows" {
			name += ".exe"
		}
		bin := filepath.Join(dir, name)
		cmd := exec.Command("go", "build", "-o", bin, "github.com/andrewloable/HoleBridge/cmd/holebridge")
		cmd.Env = append(os.Environ(), "CGO_ENABLED=0")
		if out, err := cmd.CombinedOutput(); err != nil {
			hostBinErr = fmt.Errorf("go build cmd/holebridge: %v\n%s", err, out)
			return
		}
		hostBinPath = bin
	})
	if hostBinErr != nil {
		t.Fatalf("%v", hostBinErr)
	}
	return hostBinPath
}

// harnessKeys returns the test application key and the test host key. Both come from spec/vectors/key-derivation.json,
// its first entry: the application key is bytes 0x00 to 0x1f, and the host key is the entry's normalized key, typed
// with a dash after every third symbol.
func harnessKeys(t *testing.T) ([32]byte, string) {
	t.Helper()
	var v struct {
		Keys []struct {
			AppKey     string `json:"appKey"`
			Normalized string `json:"normalized"`
		} `json:"keys"`
	}
	testvec.Load(t, "key-derivation.json", &v)
	if len(v.Keys) == 0 {
		t.Fatalf("key-derivation.json has no keys")
	}
	raw := testvec.Hex(t, v.Keys[0].AppKey)
	if len(raw) != 32 {
		t.Fatalf("the test application key is %d bytes, want 32", len(raw))
	}
	var appKey [32]byte
	copy(appKey[:], raw)
	symbols := string(testvec.Hex(t, v.Keys[0].Normalized))
	if len(symbols) != 9 {
		t.Fatalf("the test host key has %d symbols, want 9", len(symbols))
	}
	return appKey, symbols[0:3] + "-" + symbols[3:6] + "-" + symbols[6:9]
}

// StartTestnet starts a JS HyperDHT testnet of three nodes (interop/js/hyperdht-peer.js, its testnet role) and returns
// the nodes' bootstrap addresses as host:port. The nodes stop when the test ends.
func StartTestnet(t *testing.T) []string {
	t.Helper()
	_, ready := startHDPeer(t, "testnet", "3")
	if len(ready.Bootstrap) == 0 {
		t.Fatalf("the testnet reported no bootstrap nodes")
	}
	return ready.Bootstrap
}

// requireEngineModules skips the test (or fails it under CI) when app/engine has no node_modules: the engine peer loads
// its Holepunch modules from there, and only the pinned copies may be used.
func requireEngineModules(t *testing.T) {
	t.Helper()
	for _, name := range []string{"b4a", "bare-pipe", "bare-tcp", "udx-native", "hyperdht"} {
		pkg := filepath.Join("..", "app", "engine", "node_modules", name, "package.json")
		if _, err := os.Stat(pkg); err != nil {
			skipInterop(t, "interop: app/engine has no %s; run npm ci in app/engine", name)
		}
	}
}

// engineBare returns the bare runtime the engine peer runs under: the one app/engine pins (npm ci installs it), else
// bare on PATH.
func engineBare(t *testing.T) string {
	t.Helper()
	shim := "bare"
	if runtime.GOOS == "windows" {
		shim = "bare.cmd" // npm's Windows shim; the plain name is a shell script there
	}
	pinned := filepath.Join("..", "app", "engine", "node_modules", ".bin", shim)
	if _, err := os.Stat(pinned); err == nil {
		abs, err := filepath.Abs(pinned)
		if err != nil {
			t.Fatalf("bare path: %v", err)
		}
		return abs
	}
	if p, err := exec.LookPath("bare"); err == nil {
		return p
	}
	skipInterop(t, "interop: bare is not installed; run npm ci in app/engine")
	return ""
}

// hostOutput is the holebridge host's stdout. It keeps every byte for failure messages, and it closes banner when the
// banner's Hosting line arrives.
type hostOutput struct {
	mu     sync.Mutex
	all    bytes.Buffer
	line   []byte
	banner chan struct{}
	seen   bool
}

func (o *hostOutput) Write(p []byte) (int, error) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.all.Write(p)
	o.line = append(o.line, p...)
	for {
		i := bytes.IndexByte(o.line, '\n')
		if i < 0 {
			break
		}
		text := string(o.line[:i])
		o.line = o.line[i+1:]
		if !o.seen && strings.HasPrefix(text, "Hosting ") {
			o.seen = true
			close(o.banner)
		}
	}
	return len(p), nil
}

func (o *hostOutput) text() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.all.String()
}

// hostProc is a running holebridge host.
type hostProc struct {
	dir      string // the config directory
	cmd      *exec.Cmd
	out      *hostOutput
	stderr   *syncBuffer
	exited   chan struct{} // closed when the process has exited and its output is drained
	stopOnce sync.Once
}

// StartHost runs holebridge host on a new config directory. The directory holds hostJSON as host.json (mode 0600) and
// appKey as app.key (mode 0600). The host joins the testnet of bootstrap (HOLEBRIDGE_BOOTSTRAP), and the call returns
// once the host has printed its banner. The directory is removed and the host stopped when the test ends.
//
// hostJSON is the host's configuration, as docs/cli.md#host.json describes it. The harness uses lan.enabled false so
// that the host does not bind the default LAN ports, which another host on the machine may hold.
func StartHost(t *testing.T, bootstrap []string, hostJSON string, appKey [32]byte) *hostProc {
	t.Helper()
	h, err := startHostProc(t, bootstrap, hostJSON, appKey)
	if err != nil {
		t.Fatalf("%v", err)
	}
	return h
}

// startHostProc is StartHost, except that a host that prints no banner is returned as an error, with its output in it, so
// that a caller can start the host again: startLANHost does, when a LAN port was taken between its pick and the bind. Setup
// failures still fail the test.
func startHostProc(t *testing.T, bootstrap []string, hostJSON string, appKey [32]byte) (*hostProc, error) {
	t.Helper()
	return startHostProcWith(t, nil, bootstrap, hostJSON, appKey)
}

// startHostProcWith is startHostProc with the global options given before the command, such as --log-level debug (the
// log-scanning tests of logcheck_test.go run the host at debug level). With no options it is startHostProc.
func startHostProcWith(t *testing.T, globals []string, bootstrap []string, hostJSON string, appKey [32]byte) (*hostProc, error) {
	t.Helper()
	bin := hostBinary(t)

	// A short name: the control socket's path has a length limit (about 104 bytes on macOS).
	dir, err := os.MkdirTemp("", "hbh")
	if err != nil {
		t.Fatalf("host config directory: %v", err)
	}
	// Registered before the host's stop, so cleanup runs the stop first and removes the directory after it.
	t.Cleanup(func() { os.RemoveAll(dir) })
	if err := os.WriteFile(filepath.Join(dir, "host.json"), []byte(hostJSON), 0o600); err != nil {
		t.Fatalf("write host.json: %v", err)
	}
	if err := config.SaveAppKey(dir, appKey); err != nil {
		t.Fatalf("write app.key: %v", err)
	}

	h := &hostProc{
		dir:    dir,
		cmd:    exec.Command(bin, append(append([]string{}, globals...), "--config", dir, "host")...),
		out:    &hostOutput{banner: make(chan struct{})},
		stderr: &syncBuffer{},
		exited: make(chan struct{}),
	}
	h.cmd.Env = append(os.Environ(), "HOLEBRIDGE_BOOTSTRAP="+strings.Join(bootstrap, ","))
	h.cmd.Stdout = h.out
	h.cmd.Stderr = h.stderr
	if err := h.cmd.Start(); err != nil {
		t.Fatalf("start holebridge host: %v", err)
	}
	go func() {
		h.cmd.Wait()
		close(h.exited)
	}()
	t.Cleanup(h.stop)

	select {
	case <-h.out.banner:
	case <-h.exited:
		return h, fmt.Errorf("holebridge host exited before its banner: stdout: %s stderr: %s", h.out.text(), h.stderr.String())
	case <-time.After(harnessBannerTimeout):
		return h, fmt.Errorf("no banner from holebridge host within %v: stdout: %s stderr: %s",
			harnessBannerTimeout, h.out.text(), h.stderr.String())
	}
	return h, nil
}

// stop interrupts the host, waits for it to exit (it removes its lock and socket on the way), and kills it if it does
// not exit in time.
func (h *hostProc) stop() {
	h.stopOnce.Do(func() {
		if err := h.cmd.Process.Signal(os.Interrupt); err != nil {
			h.cmd.Process.Kill()
		}
		select {
		case <-h.exited:
		case <-time.After(harnessStopTimeout):
			h.cmd.Process.Kill()
			<-h.exited
		}
	})
}

// peerLine is one line the engine peer writes: a reply to a command (ID set), or an event (Event set).
type peerLine struct {
	ID       int    `json:"id"`
	Event    string `json:"event"`
	OK       bool   `json:"ok"`
	Code     string `json:"code"`
	Detail   string `json:"detail"`
	Route    string `json:"route"`
	Conn     int    `json:"conn"`
	Data     string `json:"data"`
	Found    bool   `json:"found"`   // find-host: a verified reply came back (lan_test.go)
	Address  string `json:"address"` // find-host: the address that answered
	Port     int    `json:"port"`    // find-host: the host's LAN TCP port from the reply
	Services []struct {
		Name     string `json:"name"`
		Kind     int    `json:"kind"`
		PortHint int    `json:"portHint"`
	} `json:"services"`
	Ports []struct {
		Service string `json:"service"`
		Port    int    `json:"port"`
	} `json:"ports"`
}

// enginePeer is the app engine running as a child process (interop/engine/engine-peer.js under bare).
type enginePeer struct {
	peer   *jsNode
	nextID int
	events []string // the engine's events, as the lines the peer wrote, in order
}

// StartEngine starts the app engine on the testnet of bootstrap and returns once its ready line arrives. The engine
// stops when the test ends (its stdin closes, and it ends its sessions first).
func StartEngine(t *testing.T, bootstrap []string) *enginePeer {
	t.Helper()
	requireEngineModules(t)
	bare := engineBare(t)
	dir, err := filepath.Abs("engine")
	if err != nil {
		t.Fatalf("interop/engine: %v", err)
	}
	cmd := exec.Command(bare, "engine-peer.js", "--bootstrap", strings.Join(bootstrap, ","))
	cmd.Dir = dir
	peer := startPeer(t, cmd)
	var ready struct {
		Ready bool   `json:"ready"`
		Role  string `json:"role"`
	}
	peer.receive(&ready, harnessReadyTimeout, "the engine's ready line")
	if !ready.Ready || ready.Role != "engine" {
		t.Fatalf("engine peer sent a first line that is not ready: %+v: stderr: %s", ready, peer.stderr.String())
	}
	return &enginePeer{peer: peer}
}

// startPeer starts cmd with stdin and stdout piped, and reads its stdout lines in the background, as startJSProcess
// does for node. The child is stopped when the test ends.
func startPeer(t *testing.T, cmd *exec.Cmd) *jsNode {
	t.Helper()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatalf("peer stdin: %v", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatalf("peer stdout: %v", err)
	}
	n := &jsNode{
		t:      t,
		cmd:    cmd,
		stdin:  stdin,
		lines:  make(chan string),
		quit:   make(chan struct{}),
		done:   make(chan struct{}),
		stderr: &syncBuffer{},
	}
	cmd.Stderr = n.stderr
	if err := cmd.Start(); err != nil {
		t.Fatalf("start %s: %v", cmd.Path, err)
	}
	t.Cleanup(n.stop)
	go n.readLines(stdout)
	return n
}

// call sends one command to the engine peer and returns its reply. Events that arrive before the reply are kept in
// e.events. A reply for another command cannot arrive, because the calls are sequential, so one is a failure.
func (e *enginePeer) call(t *testing.T, cmd map[string]any, timeout time.Duration) peerLine {
	t.Helper()
	e.nextID++
	cmd["id"] = e.nextID
	e.peer.send(cmd)
	for {
		var raw json.RawMessage
		e.peer.receive(&raw, timeout, fmt.Sprintf("the reply to %v", cmd["cmd"]))
		var line peerLine
		if err := json.Unmarshal(raw, &line); err != nil {
			t.Fatalf("engine peer line is not JSON: %q", raw)
		}
		if line.Event != "" {
			e.events = append(e.events, string(raw))
			continue
		}
		if line.ID != e.nextID {
			t.Fatalf("engine peer replied to id %d while %d was waiting: %s", line.ID, e.nextID, raw)
		}
		return line
	}
}

// servicePort returns the local port the engine bound for the named service in a connect reply.
func servicePort(t *testing.T, reply peerLine, name string) int {
	t.Helper()
	for _, p := range reply.Ports {
		if p.Service == name {
			return p.Port
		}
	}
	t.Fatalf("connect reply binds no port for service %q: %+v", name, reply.Ports)
	return 0
}

// StartEchoTCP starts a TCP server on 127.0.0.1 that writes back every byte it reads, and returns its port. Its
// connections are closed when the test ends.
func StartEchoTCP(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("echo listener: %v", err)
	}
	var mu sync.Mutex
	var conns []net.Conn
	t.Cleanup(func() {
		ln.Close()
		mu.Lock()
		defer mu.Unlock()
		for _, c := range conns {
			c.Close()
		}
	})
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			mu.Lock()
			conns = append(conns, c)
			mu.Unlock()
			go func() {
				defer c.Close()
				io.Copy(c, c)
			}()
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

// StartEchoUDP starts a UDP server on 127.0.0.1 that sends every datagram back to its sender, and returns its port. The
// socket is closed when the test ends.
func StartEchoUDP(t *testing.T) int {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("echo datagram socket: %v", err)
	}
	t.Cleanup(func() { pc.Close() })
	go func() {
		buf := make([]byte, 64<<10)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			pc.WriteTo(buf[:n], from)
		}
	}()
	return pc.LocalAddr().(*net.UDPAddr).Port
}

// harnessHostJSON is the host.json of the harness host: one TCP service, the echo server, on kind tcp (so the host does
// not probe it), and the LAN responder off.
func harnessHostJSON(t *testing.T, hostKey string, echoPort int) string {
	t.Helper()
	b, err := json.Marshal(map[string]any{
		"key": hostKey,
		"services": map[string]any{
			"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echoPort), "kind": "tcp"},
		},
		"lan": map[string]any{"enabled": false},
	})
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	return string(b)
}

// TestHarness_EngineEchoesOneKilobyte: a Go host with one TCP echo service joins a JS testnet. The app engine connects
// to the host by its key and application key, and 1 KB sent through the engine's local listener for the service comes
// back unchanged.
func TestHarness_EngineEchoesOneKilobyte(t *testing.T) {
	bootstrap := StartTestnet(t)
	echoPort := StartEchoTCP(t)
	appKey, hostKey := harnessKeys(t)
	StartHost(t, bootstrap, harnessHostJSON(t, hostKey, echoPort), appKey)
	engine := StartEngine(t, bootstrap)

	const host = "home"
	reply := engine.call(t, map[string]any{
		"cmd":    "connect",
		"host":   host,
		"key":    hostKey,
		"appKey": hex.EncodeToString(appKey[:]),
		"bind":   "127.0.0.1",
		"ports":  []any{},
	}, harnessConnectTimeout)
	if !reply.OK {
		t.Fatalf("connect %s: %s %s; events: %v", host, reply.Code, reply.Detail, engine.events)
	}
	if reply.Route != "direct" {
		t.Errorf("connect route is %q, want direct (LAN is off and the testnet is loopback)", reply.Route)
	}
	var echo bool
	for _, s := range reply.Services {
		if s.Name == "echo" && s.Kind == 3 { // kind 3 is tcp (spec/ipc.md, Encoding)
			echo = true
		}
	}
	if !echo {
		t.Fatalf("connect reply lists no tcp service named echo: %+v", reply.Services)
	}
	port := servicePort(t, reply, "echo")

	open := engine.call(t, map[string]any{"cmd": "open", "port": port}, harnessIOTimeout)
	if !open.OK {
		t.Fatalf("open the echo service on local port %d: %s", port, open.Detail)
	}

	payload := make([]byte, harnessPayloadBytes)
	if _, err := rand.Read(payload); err != nil {
		t.Fatalf("random payload: %v", err)
	}
	sent := engine.call(t, map[string]any{
		"cmd":  "send",
		"conn": open.Conn,
		"data": base64.StdEncoding.EncodeToString(payload),
	}, harnessIOTimeout)
	if !sent.OK {
		t.Fatalf("send %d bytes through the engine: %s", len(payload), sent.Detail)
	}
	echoed, err := base64.StdEncoding.DecodeString(sent.Data)
	if err != nil {
		t.Fatalf("echoed bytes are not base64: %v", err)
	}
	if !bytes.Equal(echoed, payload) {
		t.Fatalf("echo returned %d bytes that differ from the %d sent", len(echoed), len(payload))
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
