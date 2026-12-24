package logcheck

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/cli"
	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/host"
	"github.com/andrewloable/HoleBridge/internal/host/hosttest"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/links"
	"github.com/andrewloable/HoleBridge/internal/mux"
	"github.com/andrewloable/HoleBridge/internal/protocol"
	"github.com/andrewloable/HoleBridge/internal/relay"
	"github.com/andrewloable/HoleBridge/internal/testvec"
	"github.com/andrewloable/HoleBridge/pears/hyperdht"
	"github.com/andrewloable/HoleBridge/pears/noise"
)

// recorder is a TB that keeps what Assert reports, so that a test can see the reports without failing.
type recorder struct {
	msgs []string
}

func (r *recorder) Helper() {}

func (r *recorder) Errorf(format string, args ...any) {
	r.msgs = append(r.msgs, fmt.Sprintf(format, args...))
}

// selfCheckKey is a valid normalized key. It is a test value, and no test prints it.
const selfCheckKey = "ABC234XYZ"

// selfCheckBytes is a 32-byte test value: bytes 0 to 31.
func selfCheckBytes() []byte {
	b := make([]byte, 32)
	for i := range b {
		b[i] = byte(i)
	}
	return b
}

// selfCheckSecrets returns one secret of each kind, with a name that no encoding can contain.
func selfCheckSecrets() []Secret {
	return []Secret{
		Key("self-check key", selfCheckKey),
		Bytes("self-check bytes", selfCheckBytes()),
		Text("self-check text", "logcheck-marker.example.test"),
	}
}

// TestCapture_LoggerWritesEveryLevelAtDebug: a logger from Capture keeps debug records, which the production level
// would drop at info, and renders them as the text handler does.
func TestCapture_LoggerWritesEveryLevelAtDebug(t *testing.T) {
	c := NewCapture()
	c.Logger().Debug("probe", "service", "echo")
	got := c.String()
	if !strings.Contains(got, "level=DEBUG") || !strings.Contains(got, "msg=probe") {
		t.Fatalf("capture holds %q, want the debug record", got)
	}
}

// TestCapture_KeepsWritesFromStreams: a Capture given as a stream keeps what is written to it.
func TestCapture_KeepsWritesFromStreams(t *testing.T) {
	c := NewCapture()
	fmt.Fprint(c, "first ")
	fmt.Fprint(c, "second")
	if got := c.String(); got != "first second" {
		t.Fatalf("capture holds %q, want %q", got, "first second")
	}
}

// hasText reports whether s checks text in some encoding. An encoding whose text equals an earlier one is not kept (see
// newSecret), so the forms are compared by their text, not by name.
func hasText(s Secret, text string) bool {
	for _, e := range s.encodings {
		if e.text == text {
			return true
		}
	}
	return false
}

// TestKey_ExpandsToEveryForm: a key is checked in its normalized and dashed forms, each in upper and lower case, and in
// the hex and base64 of those texts.
func TestKey_ExpandsToEveryForm(t *testing.T) {
	s := Key("k", selfCheckKey)
	dashed := selfCheckKey[0:3] + "-" + selfCheckKey[3:6] + "-" + selfCheckKey[6:9]
	b := []byte(selfCheckKey)
	db := []byte(dashed)
	for _, want := range []string{
		selfCheckKey,
		strings.ToLower(selfCheckKey),
		dashed,
		strings.ToLower(dashed),
		hex.EncodeToString(b),
		strings.ToUpper(hex.EncodeToString(b)),
		base64.StdEncoding.EncodeToString(b),
		base64.RawURLEncoding.EncodeToString(b),
		hex.EncodeToString(db),
		base64.StdEncoding.EncodeToString(db),
	} {
		if !hasText(s, want) {
			t.Errorf("the key is not checked in the text %q", want)
		}
	}
}

// reportsName reports whether one of msgs names secret name, in whatever form, as Assert words it.
func reportsName(msgs []string, name string) bool {
	for _, msg := range msgs {
		if strings.Contains(msg, "holds "+name+" in ") {
			return true
		}
	}
	return false
}

// TestKey_TypedKeyScansEveryForm: a key typed with dashes or in lower case is still checked in its normalized form, so a
// line that holds the undashed key is reported. The report names the key, never its value.
func TestKey_TypedKeyScansEveryForm(t *testing.T) {
	const typed = "abc-234-xyz"
	for _, c := range []struct{ form, text string }{
		{"typed", typed},
		{"normalized", "ABC234XYZ"},
		{"dashed", "ABC-234-XYZ"},
		{"normalized, lower case", "abc234xyz"},
		{"normalized, hex", hex.EncodeToString([]byte("ABC234XYZ"))},
		{"dashed, base64", base64.StdEncoding.EncodeToString([]byte("ABC-234-XYZ"))},
	} {
		rec := &recorder{}
		Assert(rec, "planted", "some line "+c.text+" end\n", Key("k", typed))
		if !reportsName(rec.msgs, "k") {
			t.Errorf("a line holding the key in the %s form is not reported for a key typed with dashes in lower case", c.form)
		}
	}
}

// TestHostSecrets_TypedKeyScansTheNormalizedForm: a host key typed with dashes is checked in its normalized form, and the
// key link is built from that normalized form.
func TestHostSecrets_TypedKeyScansTheNormalizedForm(t *testing.T) {
	var appKey [32]byte
	copy(appKey[:], selfCheckBytes())
	secrets, err := HostSecrets("ABC-234-XYZ", appKey)
	if err != nil {
		t.Fatalf("derive the typed host key: %v", err)
	}
	rec := &recorder{}
	Assert(rec, "planted", "key="+selfCheckKey+"\n", secrets...)
	if !reportsName(rec.msgs, "host key") {
		t.Errorf("the normalized host key is not reported for a host key typed with dashes")
	}
	rec = &recorder{}
	Assert(rec, "planted", "link="+links.KeyLink(links.DefaultBase, selfCheckKey, appKey)+"\n", secrets...)
	if !reportsName(rec.msgs, "key link") {
		t.Errorf("the key link built from the normalized host key is not reported for a host key typed with dashes")
	}
}

// TestRelaySecrets_TypedKeyScansTheNormalizedForm: a relay key typed with dashes is checked in its normalized form.
func TestRelaySecrets_TypedKeyScansTheNormalizedForm(t *testing.T) {
	var appKey [32]byte
	copy(appKey[:], selfCheckBytes())
	secrets, err := RelaySecrets("ABC-234-XYZ", appKey)
	if err != nil {
		t.Fatalf("derive the typed relay key: %v", err)
	}
	rec := &recorder{}
	Assert(rec, "planted", "key="+selfCheckKey+"\n", secrets...)
	if !reportsName(rec.msgs, "relay key") {
		t.Errorf("the normalized relay key is not reported for a relay key typed with dashes")
	}
}

// TestBytes_ExpandsToEveryForm: a binary value is checked in its raw bytes, the Go-quoted string, hex in both cases,
// base64 with and without padding in both alphabets, and the decimal list fmt prints.
func TestBytes_ExpandsToEveryForm(t *testing.T) {
	raw := selfCheckBytes()
	s := Bytes("b", raw)
	for _, want := range []string{
		string(raw),
		quoted(string(raw)),
		hex.EncodeToString(raw),
		strings.ToUpper(hex.EncodeToString(raw)),
		base64.StdEncoding.EncodeToString(raw),
		base64.RawStdEncoding.EncodeToString(raw),
		base64.URLEncoding.EncodeToString(raw),
		base64.RawURLEncoding.EncodeToString(raw),
		fmt.Sprint(raw),
	} {
		if !hasText(s, want) {
			t.Errorf("the bytes are not checked in the text %q", want)
		}
	}
}

// TestBytes_QuotedFormFindsAnEscapedLine: a binary value that a log line holds as an escaped Go string is found, as the
// text handler of log/slog writes it.
func TestBytes_QuotedFormFindsAnEscapedLine(t *testing.T) {
	raw := []byte{0x0e, 'l', 'o', 'g', 0x00, 'x'}
	c := NewCapture()
	c.Logger().Debug("query", "payload", string(raw))
	rec := &recorder{}
	if n := Assert(rec, "escaped", c.String(), Bytes("binary payload", raw)); n == 0 {
		t.Fatalf("the escaped form of a binary value was not found in %q", c.String())
	}
}

// reportsForm reports whether one of msgs names secret name and encoding form, as Assert words it.
func reportsForm(msgs []string, name, form string) bool {
	for _, msg := range msgs {
		if strings.Contains(msg, "holds "+name+" in "+form+" form") {
			return true
		}
	}
	return false
}

// TestSelfCheck_AssertFindsAPlantedSecretInEachEncoding: for every secret kind and every encoding of it, a planted
// occurrence is reported with the secret's name and that encoding's form, at the planted line. The report does not
// contain the value. (An unpadded base64 form is a prefix of the padded one, so other forms may be reported too.)
func TestSelfCheck_AssertFindsAPlantedSecretInEachEncoding(t *testing.T) {
	for _, s := range selfCheckSecrets() {
		for _, e := range s.encodings {
			rec := &recorder{}
			planted := "line one\nsome text " + e.text + " more\n"
			Assert(rec, "planted", planted, s)
			if !reportsForm(rec.msgs, s.Name(), e.form) {
				t.Errorf("planted %s in %s form: no report names it: %v", s.Name(), e.form, rec.msgs)
				continue
			}
			for _, msg := range rec.msgs {
				if !strings.Contains(msg, "planted line 2 ") {
					t.Errorf("planted %s in %s form: report %q does not name line 2", s.Name(), e.form, msg)
				}
				if strings.Contains(msg, e.text) {
					t.Errorf("report for %s in %s form prints the value", s.Name(), e.form)
				}
			}
		}
	}
}

// TestSelfCheck_ReportNamesNoValueOfAnySecret: a report of one planted secret never contains any encoding of any
// secret, so a failure cannot leak the value it reports.
func TestSelfCheck_ReportNamesNoValueOfAnySecret(t *testing.T) {
	secrets := selfCheckSecrets()
	for _, s := range secrets {
		for _, e := range s.encodings {
			rec := &recorder{}
			Assert(rec, "planted", e.text, secrets...)
			for _, msg := range rec.msgs {
				for _, other := range secrets {
					for _, oe := range other.encodings {
						if strings.Contains(msg, oe.text) {
							t.Fatalf("report %q holds an encoding of %s", msg, other.Name())
						}
					}
				}
			}
		}
	}
}

// TestSelfCheck_AssertFindsAPlantedSecretThroughTheProductionHandler: a secret written through the logger of Capture, as
// a flow writes it, is found in the capture: the text handler keeps the encoded value whole.
func TestSelfCheck_AssertFindsAPlantedSecretThroughTheProductionHandler(t *testing.T) {
	c := NewCapture()
	logger := c.Logger()
	logger.Warn("planted", "hex", hex.EncodeToString([]byte(selfCheckKey)))
	logger.Warn("planted", "b64", base64.StdEncoding.EncodeToString([]byte("logcheck-marker.example.test")))
	rec := &recorder{}
	Assert(rec, "capture", c.String(), Key("self-check key", selfCheckKey), Text("self-check text", "logcheck-marker.example.test"))
	if !reportsForm(rec.msgs, "self-check key", "normalized, hex, lower case") {
		t.Errorf("the hex of the key written through the handler was not found: %v", rec.msgs)
	}
	if !reportsForm(rec.msgs, "self-check text", "text, base64, standard") {
		t.Errorf("the base64 of the text written through the handler was not found: %v", rec.msgs)
	}
}

// TestAssert_CleanOutputReportsNothing: an output with no secret reports nothing, and an empty output too.
func TestAssert_CleanOutputReportsNothing(t *testing.T) {
	rec := &recorder{}
	if n := Assert(rec, "clean", "level=INFO msg=listening\n", selfCheckSecrets()...); n != 0 {
		t.Fatalf("Assert reported %d on a clean output: %v", n, rec.msgs)
	}
	if n := Assert(rec, "empty", "", selfCheckSecrets()...); n != 0 {
		t.Fatalf("Assert reported %d on an empty output", n)
	}
}

// TestAssert_ReportsEachPairOnceAtItsFirstLine: a secret in two lines in one form is reported once, at the first line.
func TestAssert_ReportsEachPairOnceAtItsFirstLine(t *testing.T) {
	rec := &recorder{}
	key := Key("self-check key", selfCheckKey)
	text := keysDashedText(selfCheckKey)
	n := Assert(rec, "two lines", "a\n"+text+"\n"+text+"\n", key)
	if n != 1 {
		t.Fatalf("Assert reported %d pairs, want 1 for one form on two lines: %v", n, rec.msgs)
	}
	if !strings.Contains(rec.msgs[0], "line 2") {
		t.Fatalf("report %q does not name the first line, 2", rec.msgs[0])
	}
}

// keysDashedText is the dashed form of selfCheckKey, the text the planted line holds.
func keysDashedText(normalized string) string {
	return normalized[0:3] + "-" + normalized[3:6] + "-" + normalized[6:9]
}

// TestWithout_RemovesOnlyTheDroppedLines: a flow can take out the lines a command prints on purpose, and keeps the rest
// in order.
func TestWithout_RemovesOnlyTheDroppedLines(t *testing.T) {
	out := "Key: ABC-234-XYZ\nQR line\nhttps://holebridge.loable.tech/k#x\nwarning: secret\n"
	got := Without(out, Lines("Key: ABC-234-XYZ", "https://holebridge.loable.tech/k#x"))
	if got != "QR line\nwarning: secret\n" {
		t.Fatalf("Without kept %q", got)
	}
}

// TestLines_MatchesWholeLinesOnly: Lines drops a line only when it equals one of the designed lines byte for byte. A line
// that starts with, ends with or contains a designed line is kept, so a secret added to a designed line is still scanned.
func TestLines_MatchesWholeLinesOnly(t *testing.T) {
	d := Lines("Key: ABC-234-XYZ", "abc")
	for line, want := range map[string]bool{
		"Key: ABC-234-XYZ":       true,
		"abc":                    true,
		"Key: ABC-234-XYZ extra": false,
		"xKey: ABC-234-XYZ":      false,
		"Key: ABC-234-XYZ ":      false,
		"":                       false,
		"abcd":                   false,
	} {
		if got := d(line); got != want {
			t.Errorf("Lines drop of a line of %d bytes = %v, want %v", len(line), got, want)
		}
	}
}

// TestWithout_ExactLinesKeepALeakOnADesignedLine: a designed line with a secret appended is not removed, so the scan
// finds the secret on it.
func TestWithout_ExactLinesKeepALeakOnADesignedLine(t *testing.T) {
	out := "Key: ABC-234-XYZ\nKey: ABC-234-XYZ 414243\nother\n"
	got := Without(out, Lines("Key: ABC-234-XYZ"))
	if want := "Key: ABC-234-XYZ 414243\nother\n"; got != want {
		t.Fatalf("Without kept %q, want %q", got, want)
	}
}

// Flow tests. Each one runs a real flow in process with its logs captured at debug level, and asserts that no captured
// line holds a secret of the flow in any encoding (Assert). The secrets are the test vectors' keys and the material
// they derive (internal/keys), the payload marker and bytes, and a forwarded DNS name. Nothing is printed on a failure
// but a name, an encoding and a line.

const (
	flowAnnounceWait = 30 * time.Second // a host's announce or a relay's pairing may take this long to reach the testnet
	flowIOWait       = 30 * time.Second // one echo, or one datagram, through the host
	flowStopWait     = 10 * time.Second // after a host's context ends, before its Run must have returned
)

// vectorKeys returns the host key and the application key of the first entry of spec/vectors/key-derivation.json, and
// the relay key that vector gives under that application key. They are test values; no test prints them.
func vectorKeys(t *testing.T) (hostKey string, appKey [32]byte, relayKey string) {
	t.Helper()
	var v struct {
		Keys []struct {
			AppKey     string `json:"appKey"`
			Normalized string `json:"normalized"`
		} `json:"keys"`
		RelayKeys []struct {
			AppKey     string `json:"appKey"`
			Normalized string `json:"normalized"`
		} `json:"relayKeys"`
	}
	testvec.Load(t, "key-derivation.json", &v)
	if len(v.Keys) == 0 {
		t.Fatalf("key-derivation.json has no keys")
	}
	raw := testvec.Hex(t, v.Keys[0].AppKey)
	if len(raw) != 32 {
		t.Fatalf("the test application key is %d bytes, want 32", len(raw))
	}
	copy(appKey[:], raw)
	hostKey = string(testvec.Hex(t, v.Keys[0].Normalized))
	if _, err := keys.Normalize(hostKey); err != nil {
		t.Fatalf("the test host key is not a normalized key")
	}
	// A relay key that is the host key's text would make the two secrets one for the scan, so the first relay key that
	// differs from the host key is taken. The vector has such a key under the test application key.
	for _, k := range v.RelayKeys {
		key := string(testvec.Hex(t, k.Normalized))
		if bytes.Equal(testvec.Hex(t, k.AppKey), appKey[:]) && key != hostKey {
			return hostKey, appKey, key
		}
	}
	t.Fatalf("key-derivation.json has no relay key under the test application key that differs from the host key")
	return "", [32]byte{}, ""
}

// keyMaterial returns the secrets that a host key and an application key make (HostSecrets), and fails the test when
// the key does not derive.
func keyMaterial(t *testing.T, hostKey string, appKey [32]byte) []Secret {
	t.Helper()
	s, err := HostSecrets(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	return s
}

// relayMaterial returns the secrets that a relay key and an application key make (RelaySecrets), and fails the test when
// the key does not derive.
func relayMaterial(t *testing.T, relayKey string, appKey [32]byte) []Secret {
	t.Helper()
	s, err := RelaySecrets(relayKey, appKey)
	if err != nil {
		t.Fatalf("derive the relay key: %v", err)
	}
	return s
}

// payloadMaterial returns the secrets a flow's payload carries: its marker text and its bytes.
func payloadMaterial(marker string, payload []byte) []Secret {
	return []Secret{Text("payload marker", marker), Bytes("payload bytes", payload)}
}

// randomBytes returns n bytes from crypto/rand.
func randomBytes(t *testing.T, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatalf("random bytes: %v", err)
	}
	return b
}

// echoTCP starts a TCP echo server on 127.0.0.1 and returns its port. It stops when the test ends.
func echoTCP(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("echo listener: %v", err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				io.Copy(c, c)
			}()
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

// echoUDP starts a UDP server on 127.0.0.1 that sends every datagram back to its sender, and returns its port.
func echoUDP(t *testing.T) int {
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

// closedPort returns a TCP port on 127.0.0.1 that nothing listens on, so a dial to it is refused at once.
func closedPort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("closed port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	ln.Close()
	return port
}

// dnsQuery returns a DNS query for name, type A and class IN, in wire format (RFC 1035): a header with one question.
func dnsQuery(id uint16, name string) []byte {
	b := []byte{byte(id >> 8), byte(id), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0}
	for _, label := range strings.Split(name, ".") {
		b = append(b, byte(len(label)))
		b = append(b, label...)
	}
	return append(b, 0, 0, 1, 0, 1)
}

// loadHostConfig writes doc as host.json (mode 0600) in a new directory and loads it with config.Load.
func loadHostConfig(t *testing.T, doc map[string]any) *config.Config {
	t.Helper()
	b, err := json.Marshal(doc)
	if err != nil {
		t.Fatalf("encode host.json: %v", err)
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "host.json"), b, 0o600); err != nil {
		t.Fatalf("write host.json: %v", err)
	}
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatalf("config.Load: %v", err)
	}
	return cfg
}

// runHost runs h until the test ends. The returned stop ends the host and waits until its Run has returned; the
// cleanup calls it too, so calling it twice is safe.
func runHost(t *testing.T, h *host.Host) (stop func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.Run(ctx) }()
	var once sync.Once
	stop = func() {
		once.Do(func() {
			cancel()
			select {
			case err := <-done:
				if err != nil {
					t.Errorf("host Run: %v", err)
				}
			case <-time.After(flowStopWait):
				t.Errorf("the host did not stop within %v of its context ending", flowStopWait)
			}
		})
	}
	t.Cleanup(stop)
	return stop
}

// retryUntil calls try until it succeeds or flowAnnounceWait passes, and returns the value of the success. A host's
// announce reaches the testnet a moment after its Run starts, so the first dial may find nothing.
func retryUntil[T any](t *testing.T, what string, try func() (T, error)) T {
	t.Helper()
	deadline := time.Now().Add(flowAnnounceWait)
	for {
		v, err := try()
		if err == nil {
			return v
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s: %v", what, err)
		}
		time.Sleep(250 * time.Millisecond)
	}
}

// echoRoundTrip writes payload to st and reads the same number of bytes back within flowIOWait. The echo must be payload.
func echoRoundTrip(t *testing.T, st io.ReadWriter, payload []byte) {
	t.Helper()
	got := make([]byte, len(payload))
	done := make(chan error, 1)
	go func() {
		if _, err := st.Write(payload); err != nil {
			done <- err
			return
		}
		_, err := io.ReadFull(st, got)
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("echo of %d bytes: %v", len(payload), err)
		}
	case <-time.After(flowIOWait):
		t.Fatalf("no echo of %d bytes within %v", len(payload), flowIOWait)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("the echo of %d bytes differs from the payload", len(payload))
	}
}

// newFlowDHT returns a HyperDHT node on the testnet, with kp as its default key pair (nil for a random one), ephemeral as
// the relay flow needs it. It is closed when the test ends.
func newFlowDHT(t *testing.T, tn *hyperdht.Testnet, kp *noise.KeyPair) *hyperdht.DHT {
	t.Helper()
	d, err := hyperdht.New(hyperdht.Config{Bootstrap: tn.Bootstrap, DefaultKeyPair: kp, Ephemeral: true})
	if err != nil {
		t.Fatalf("hyperdht.New: %v", err)
	}
	t.Cleanup(func() { d.Close() })
	return d
}

// noiseKeyPair returns the noise key pair of an ed25519 private key, as the DHT takes it.
func noiseKeyPair(priv ed25519.PrivateKey) noise.KeyPair {
	var kp noise.KeyPair
	copy(kp.Public[:], priv.Public().(ed25519.PublicKey))
	copy(kp.Secret[:], priv)
	return kp
}

// randomHex returns n random bytes in lower-case hex.
func randomHex(t *testing.T, n int) string {
	t.Helper()
	return hex.EncodeToString(randomBytes(t, n))
}

// TestFlow_HostSessionStreamAndDatagramLogNoSecret: an in-process host (internal/host) with a TCP service, a refused
// service and a UDP service that carries a DNS query, serves one app session (internal/host/hosttest). The app opens a
// stream with a payload that carries a marker, reads the echo back, is refused by the two other services, and sends
// datagrams. The host's log, at debug level, holds no secret of the flow.
func TestFlow_HostSessionStreamAndDatagramLogNoSecret(t *testing.T) {
	tn := hyperdht.NewTestnet(t, 10)
	hostKey, appKey, _ := vectorKeys(t)
	d, err := keys.Derive(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	hostPub := [32]byte(d.Host.Public().(ed25519.PublicKey))

	echo, udpEcho, refused := echoTCP(t), echoUDP(t), closedPort(t)
	cfg := loadHostConfig(t, map[string]any{
		"key": hostKey,
		"services": map[string]any{
			"echo":    map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echo), "kind": "tcp"},
			"dns":     map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", udpEcho), "kind": "udp"},
			"refused": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", refused), "kind": "tcp"},
		},
		"lan": map[string]any{"enabled": false},
	})
	logs := NewCapture()
	h, err := host.New(cfg, appKey, host.Options{DHT: tn.Nodes[0], Log: logs.Logger()})
	if err != nil {
		t.Fatalf("host.New: %v", err)
	}
	stopHost := runHost(t, h)

	c := retryUntil(t, "connect to the host", func() (*hosttest.Client, error) {
		return hosttest.Connect(tn.Nodes[1], hostPub, d.Client)
	})

	marker := "logcheck-payload-" + randomHex(t, 12)
	payload := append([]byte(marker), randomBytes(t, 1024)...)
	st, err := c.Open("echo")
	if err != nil {
		t.Fatalf("open the echo service: %v", err)
	}
	echoRoundTrip(t, st, payload)
	st.Close()

	for _, name := range []string{"refused", "missing"} {
		_, err := c.Open(name)
		var rej *mux.RejectError
		if !errors.As(err, &rej) {
			t.Fatalf("open %s: want a host refusal", name)
		}
	}

	query := dnsQuery(0x1d2e, "logcheck-dns.example.test")
	if err := c.Send(protocol.Flow{Flow: 7, Service: "dns", Payload: query}); err != nil {
		t.Fatalf("send the first datagram: %v", err)
	}
	dctx, dcancel := context.WithTimeout(context.Background(), flowIOWait)
	defer dcancel()
	got, err := c.Datagram(dctx)
	if err != nil || !bytes.Equal(got.Payload, query) {
		t.Fatalf("the UDP service did not echo the first query: %v", err)
	}
	second := dnsQuery(0x1d2f, "logcheck-dns.example.test")
	if err := c.SendDatagram(protocol.Datagram{Flow: 7, Payload: second}); err != nil {
		t.Fatalf("send the second datagram: %v", err)
	}
	if got, err = c.Datagram(dctx); err != nil || !bytes.Equal(got.Payload, second) {
		t.Fatalf("the UDP service did not echo the second query: %v", err)
	}

	if err := c.Close(); err != nil {
		t.Fatalf("close the session: %v", err)
	}
	stopHost()

	out := logs.String()
	if !strings.Contains(out, "msg=listening") {
		t.Fatalf("the host's capture holds no listening line: the capture did not read the host's log")
	}
	if !strings.Contains(out, "target refused") {
		t.Fatalf("the host's capture holds no refusal line, so the refused path was not logged")
	}
	secrets := append(keyMaterial(t, hostKey, appKey), payloadMaterial(marker, payload)...)
	secrets = append(secrets,
		Bytes("DNS query", query),
		Text("forwarded DNS name", "logcheck-dns.example.test"),
	)
	Assert(t, "host log", out, secrets...)
}

// TestFlow_ResumeTokenLogsNoSecret: a stream through an in-process host (internal/host) is opened, its client drops the
// connection and reconnects, and the stream resumes with the token the host issued (a Reattach message). The host's log,
// at debug level, holds no resume token of the flow in any encoding, and no key secret.
func TestFlow_ResumeTokenLogsNoSecret(t *testing.T) {
	tn := hyperdht.NewTestnet(t, 10)
	hostKey, appKey, _ := vectorKeys(t)
	d, err := keys.Derive(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	hostPub := [32]byte(d.Host.Public().(ed25519.PublicKey))

	echo := echoTCP(t)
	cfg := loadHostConfig(t, map[string]any{
		"key":      hostKey,
		"services": map[string]any{"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echo), "kind": "tcp"}},
		"lan":      map[string]any{"enabled": false},
	})
	logs := NewCapture()
	h, err := host.New(cfg, appKey, host.Options{DHT: tn.Nodes[0], Log: logs.Logger()})
	if err != nil {
		t.Fatalf("host.New: %v", err)
	}
	stopHost := runHost(t, h)

	c := retryUntil(t, "connect to the host", func() (*hosttest.Client, error) {
		return hosttest.Connect(tn.Nodes[1], hostPub, d.Client)
	})
	st, err := c.Open("echo")
	if err != nil {
		t.Fatalf("open the echo service: %v", err)
	}
	echoRoundTrip(t, st, []byte("before the drop"))
	if err := c.Drop(); err != nil {
		t.Fatalf("drop the connection: %v", err)
	}
	if err := c.Reconnect(); err != nil {
		t.Fatalf("reconnect: %v", err)
	}
	echoRoundTrip(t, st, []byte("after the reconnect"))

	tokens := c.ResumeTokens()
	if len(tokens) != 1 {
		t.Fatalf("the client holds %d resume tokens, want 1", len(tokens))
	}
	if tokens[0] == ([16]byte{}) {
		t.Fatalf("the host's resume token is zero")
	}
	st.Close()
	c.Close()
	// The host writes the line of the dropped session when that session's goroutine ends.
	for end := time.Now().Add(5 * time.Second); !strings.Contains(logs.String(), "session ended") && time.Now().Before(end); {
		time.Sleep(10 * time.Millisecond)
	}
	stopHost()

	out := logs.String()
	if !strings.Contains(out, "msg=listening") {
		t.Fatalf("the host's capture holds no listening line: the capture did not read the host's log")
	}
	if !strings.Contains(out, "session ended") {
		t.Fatalf("the host's capture holds no session ended line: the drop was not logged")
	}
	secrets := keyMaterial(t, hostKey, appKey)
	for _, tk := range tokens {
		secrets = append(secrets, Bytes("resume token", tk[:]))
	}
	Assert(t, "host log", out, secrets...)
}

// awaitRelayedSession waits until h lists one session on the relay route, as the relay flow's proof that the stream came
// through the relay, and fails the test when none does within flowAnnounceWait.
func awaitRelayedSession(t *testing.T, h *host.Host) {
	t.Helper()
	deadline := time.Now().Add(flowAnnounceWait)
	for {
		ss := h.Sessions()
		if len(ss) == 1 && ss[0].Route == "relay" {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the host lists %d session(s), not one on the relay route", len(ss))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// TestFlow_RelayedSessionLogsNoSecret: a holebridge relay (internal/relay) and an in-process host with the relay key set
// and forced off the direct path (hyperdht.ForceRelayForTest) meet an app session whose DHT node has the member key pair
// and offers the relay. A stream with a payload marker echoes through the relay. Neither the host's log nor the relay's
// log, at debug level, holds a secret of the flow.
func TestFlow_RelayedSessionLogsNoSecret(t *testing.T) {
	tn := hyperdht.NewTestnet(t, 10)
	hostKey, appKey, relayKey := vectorKeys(t)
	d, err := keys.Derive(hostKey, appKey)
	if err != nil {
		t.Fatalf("derive the host key: %v", err)
	}
	hostPub := [32]byte(d.Host.Public().(ed25519.PublicKey))
	member, err := host.DefaultKeyPair(relayKey, appKey)
	if err != nil {
		t.Fatalf("the member key pair: %v", err)
	}
	serverPub, err := host.RelayServerPublicKey(relayKey, appKey)
	if err != nil {
		t.Fatalf("the relay server key: %v", err)
	}

	relayLogs := NewCapture()
	rctx, rcancel := context.WithCancel(context.Background())
	t.Cleanup(rcancel)
	rel, err := relay.Run(rctx, relayKey, appKey, tn.Nodes[2], relayLogs.Logger())
	if err != nil {
		t.Fatalf("relay.Run: %v", err)
	}

	hostDHT := newFlowDHT(t, tn, member)
	hyperdht.ForceRelayForTest(t, hostDHT)
	echo := echoTCP(t)
	cfg := loadHostConfig(t, map[string]any{
		"key":      hostKey,
		"relay":    relayKey,
		"services": map[string]any{"echo": map[string]any{"target": fmt.Sprintf("127.0.0.1:%d", echo), "kind": "tcp"}},
		"lan":      map[string]any{"enabled": false},
	})
	logs := NewCapture()
	h, err := host.New(cfg, appKey, host.Options{DHT: hostDHT, Log: logs.Logger()})
	if err != nil {
		t.Fatalf("host.New: %v", err)
	}
	stopHost := runHost(t, h)

	clientDHT := newFlowDHT(t, tn, member)
	clientKP := noiseKeyPair(d.Client)
	relayThrough := func(bool) *[32]byte {
		k := serverPub
		return &k
	}
	conn := retryUntil(t, "connect through the relay", func() (*hyperdht.Conn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), flowAnnounceWait)
		defer cancel()
		return clientDHT.Connect(ctx, hostPub, hyperdht.ConnectOptions{KeyPair: &clientKP, RelayThrough: relayThrough})
	})
	c, err := hosttest.Attach(conn)
	if err != nil {
		t.Fatalf("the app session over the relay: %v", err)
	}

	marker := "logcheck-payload-" + randomHex(t, 12)
	payload := append([]byte(marker), randomBytes(t, 32<<10)...)
	st, err := c.Open("echo")
	if err != nil {
		t.Fatalf("open the echo service through the relay: %v", err)
	}
	echoRoundTrip(t, st, payload)
	if rel.Pairings() == 0 {
		t.Fatalf("the relay paired no connection, so the echo did not cross it")
	}
	awaitRelayedSession(t, h)
	st.Close()
	c.Close()
	stopHost()
	rcancel()

	secrets := append(keyMaterial(t, hostKey, appKey), relayMaterial(t, relayKey, appKey)...)
	secrets = append(secrets, payloadMaterial(marker, payload)...)
	if out := logs.String(); !strings.Contains(out, "msg=listening") {
		t.Fatalf("the host's capture holds no listening line: the capture did not read the host's log")
	} else {
		Assert(t, "host log", out, secrets...)
	}
	Assert(t, "relay log", relayLogs.String(), secrets...)
}

// cliFlow runs holebridge command lines in process (cli.Run) on one config directory, and keeps every line they print.
type cliFlow struct {
	t      *testing.T
	dir    string
	getenv map[string]string
	stdout strings.Builder
	stderr strings.Builder
}

// cliResult is what one command line printed, and the code it exited with.
type cliResult struct {
	code int
	out  string
	err  string
}

// run runs one command line at debug level and keeps what it printed. The arguments are not printed anywhere: they may
// hold a key.
func (f *cliFlow) run(command string, args ...string) cliResult {
	f.t.Helper()
	outC, errC := NewCapture(), NewCapture()
	full := append([]string{"--config", f.dir, "--log-level", "debug", command}, args...)
	code := cli.Run(full, cli.Env{
		Stdout: outC,
		Stderr: errC,
		Getenv: func(k string) string { return f.getenv[k] },
		Now:    time.Now,
	})
	res := cliResult{code: code, out: outC.String(), err: errC.String()}
	f.stdout.WriteString(res.out)
	f.stderr.WriteString(res.err)
	return res
}

// expect runs one command line and fails the test unless it exits with code. The failure names the command only.
func (f *cliFlow) expect(code int, command string, args ...string) cliResult {
	f.t.Helper()
	res := f.run(command, args...)
	if res.code != code {
		f.t.Fatalf("holebridge %s exited %d, want %d", command, res.code, code)
	}
	return res
}

// hasLine reports whether out has a line equal to line. A failure built from it names no line, since an expected line
// may be a key.
func hasLine(out, line string) bool {
	for _, l := range strings.Split(out, "\n") {
		if l == line {
			return true
		}
	}
	return false
}

// loadedHostKey returns the host key that host.json in dir holds, as Load normalizes it.
func loadedHostKey(t *testing.T, dir string) string {
	t.Helper()
	cfg, err := config.Load(dir)
	if err != nil {
		t.Fatalf("load host.json: %v", err)
	}
	return cfg.Key
}

// TestFlow_CLICommandsLogNoSecret: the holebridge command lines key, key add, app-key, service, status, relay --new-key and relay
// check run in process on one config directory, with --log-level debug. Keys are set, shown and rotated, bad keys are
// refused, services are added and removed, and a relay (internal/relay) that the relay key file names is checked by
// relay check. Every line the commands print on stderr, and every line on stdout that is not one of the lines a command
// prints on purpose (the key and its link, the app key, a new PIN, the relay key), holds no secret of the flow.
func TestFlow_CLICommandsLogNoSecret(t *testing.T) {
	tn := hyperdht.NewTestnet(t, 10)
	hostKey, appKey, _ := vectorKeys(t)
	echo, udpEcho := echoTCP(t), echoUDP(t)
	f := &cliFlow{t: t, dir: t.TempDir(), getenv: map[string]string{"HOLEBRIDGE_BOOTSTRAP": strings.Join(tn.Bootstrap, ",")}}
	hostKeys := []string{hostKey}
	appKeys := [][32]byte{appKey}
	var relayKeys []string

	appHex := keys.FormatAppKey(appKey)
	f.expect(0, "app-key", "--set", appHex)
	f.expect(0, "key", "--set", keys.Format(hostKey))

	show := f.expect(0, "key")
	if !hasLine(show.out, "Key: "+keys.Format(hostKey)) {
		t.Fatalf("holebridge key printed no Key line")
	}
	if !hasLine(show.out, links.KeyLink(links.DefaultBase, hostKey, appKey)) {
		t.Fatalf("holebridge key printed no key link")
	}
	shown := f.expect(0, "app-key")
	if !hasLine(shown.out, appHex) || !strings.Contains(shown.err, "warning:") {
		t.Fatalf("holebridge app-key printed no application key line, or no warning")
	}

	f.expect(0, "key", "--rotate")
	rotatedKey := loadedHostKey(t, f.dir)
	hostKeys = append(hostKeys, rotatedKey)
	f.expect(0, "app-key", "--rotate")
	rotatedApp, err := config.LoadAppKey(f.dir)
	if err != nil {
		t.Fatalf("load app.key after the rotation: %v", err)
	}
	appKeys = append(appKeys, rotatedApp)

	f.expect(1, "app-key", "--new")
	// One symbol too many, and one digit too many: the refusals must not repeat what was typed.
	f.expect(1, "key", "--set", keys.Format(rotatedKey)+"Z")
	f.expect(1, "app-key", "--set", keys.FormatAppKey(rotatedApp)+"0")

	f.expect(0, "service", "add", "echo", fmt.Sprintf("127.0.0.1:%d", echo), "--kind", "tcp")
	f.expect(0, "service", "add", "dns", fmt.Sprintf("127.0.0.1:%d", udpEcho), "--kind", "udp")
	if list := f.expect(0, "service", "ls"); !strings.Contains(list.out, "dns") {
		t.Fatalf("service ls does not list the dns service")
	}
	f.expect(0, "key", "--pin")
	f.expect(0, "key", "add", "friends", "--services", "echo", "--pin")
	f.expect(0, "service", "rm", "dns")
	pinned, err := config.Load(f.dir)
	if err != nil {
		t.Fatalf("load host.json: %v", err)
	}
	friends := pinned.Keys["friends"]
	identity, err := config.LoadIdentity(f.dir)
	if err != nil {
		t.Fatalf("load identity.key: %v", err)
	}
	f.expect(1, "status") // no host runs in this directory

	f.expect(0, "relay", "--new-key")
	relayFile := filepath.Join(f.dir, "relay.key")
	raw, err := os.ReadFile(relayFile)
	if err != nil {
		t.Fatalf("read relay.key: %v", err)
	}
	relayKey, err := keys.Normalize(strings.TrimSpace(string(raw)))
	if err != nil {
		t.Fatalf("relay.key holds no relay key: %v", err)
	}
	relayKeys = append(relayKeys, relayKey)

	relayLogs := NewCapture()
	rctx, rcancel := context.WithCancel(context.Background())
	t.Cleanup(rcancel)
	if _, err := relay.Run(rctx, relayKey, rotatedApp, tn.Nodes[2], relayLogs.Logger()); err != nil {
		t.Fatalf("relay.Run: %v", err)
	}
	bootstrap := strings.Join(tn.Bootstrap, ",")
	var check cliResult
	deadline := time.Now().Add(flowAnnounceWait)
	for {
		check = f.run("relay", "check", relayFile, "--bootstrap", bootstrap)
		if check.code == 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	if check.code != 0 {
		t.Fatalf("relay check exited %d, want 0 with a member admitted and a stranger refused", check.code)
	}
	if !strings.Contains(check.out, "member: admitted") || !strings.Contains(check.out, "stranger: refused") {
		t.Fatalf("relay check did not report the member admitted and the stranger refused")
	}
	rcancel()

	var secrets []Secret
	for _, hk := range hostKeys {
		for _, ak := range appKeys {
			secrets = append(secrets, keyMaterial(t, hk, ak)...)
		}
	}
	for _, rk := range relayKeys {
		for _, ak := range appKeys {
			secrets = append(secrets, relayMaterial(t, rk, ak)...)
		}
	}

	friendsApp, err := keys.ParseAppKey(friends.AppKey)
	if err != nil {
		t.Fatalf("the scoped key's application key does not parse")
	}
	secrets = append(secrets, keyMaterial(t, friends.Key, friendsApp)...)
	secrets = append(secrets, Bytes("identity seed", identity.Seed()))
	pinLines := []string{}
	for _, pin := range []string{pinned.PIN, friends.PIN} {
		shown := pin[:4] + " " + pin[4:]
		secrets = append(secrets, Text("PIN", pin), Text("PIN as printed", shown))
		pinLines = append(pinLines, "PIN: "+shown)
	}

	// The lines a command prints on purpose are removed by exact match, so that a secret added to one of them is still
	// scanned. The key and its link are printed for every host key and application key the flow had.
	designed := append(pinLines, "Key: "+keys.Format(friends.Key), links.KeyLink(links.DefaultBase, friends.Key, friendsApp))
	for _, hk := range hostKeys {
		designed = append(designed, "Key: "+keys.Format(hk))
		for _, ak := range appKeys {
			designed = append(designed, links.KeyLink(links.DefaultBase, hk, ak))
		}
	}
	for _, ak := range appKeys {
		designed = append(designed, keys.FormatAppKey(ak))
	}
	for _, rk := range relayKeys {
		designed = append(designed, "Relay key: "+keys.Format(rk)+" (saved to "+relayFile+", mode 0600)")
	}
	Assert(t, "stdout", Without(f.stdout.String(), Lines(designed...)), secrets...)
	Assert(t, "stderr", f.stderr.String(), secrets...)
	Assert(t, "relay log", relayLogs.String(), secrets...)
}
