// Package logcheck holds the helpers of the tests that prove no log line carries a secret (docs/security.md,
// Rules for implementers, rule 1). Capture keeps what a flow writes at debug level. Key, Bytes and Text expand a
// secret into every encoding a log line could hold it in. Assert reports which secret and which encoding a captured
// output holds. It never reports the value: a failure names the secret, the encoding and the line, and nothing else.
//
// The package is test support. It does not import testing: the assertions take the small TB interface, which
// *testing.T satisfies, so the package stays out of the production binaries.
package logcheck

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"log/slog"
	"strconv"
	"strings"
	"sync"

	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/links"
	"github.com/andrewloable/HoleBridge/internal/log"
)

// TB is the part of testing.TB that the assertions use. *testing.T and *testing.B satisfy it.
type TB interface {
	Helper()
	Errorf(format string, args ...any)
}

// Capture keeps everything a flow writes at debug level: the records of its loggers, rendered by the production text
// handler (internal/log), and any bytes written to it as a command's stdout or stderr. It is safe for concurrent use,
// since a host writes from its goroutines while the test reads.
type Capture struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

// NewCapture returns an empty capture.
func NewCapture() *Capture {
	return &Capture{}
}

// Logger returns a logger at debug level whose records go to c. It is the logger a flow gives the host, the relay or
// a command, so that every line they write at any level is captured.
func (c *Capture) Logger() *slog.Logger {
	return log.New(c, slog.LevelDebug)
}

// Write appends p to the capture. It implements io.Writer.
func (c *Capture) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.Write(p)
}

// String returns everything captured so far.
func (c *Capture) String() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.String()
}

// Secret is one value that must not appear in a captured output, with each encoding it is checked in.
type Secret struct {
	name      string
	encodings []encoding
}

// encoding is one way a log line could hold a secret: its form, named for a failure, and the text it would appear as.
type encoding struct {
	form string
	text string
}

// Name returns the secret's name, as a failure reports it.
func (s Secret) Name() string {
	return s.name
}

// newSecret returns the secret with the encodings that have text. An empty text is dropped, since every output
// contains the empty string. A text that an earlier encoding already has is dropped too, so that it is reported once,
// under the first form that has it (a value with no quote, backslash or control byte is the same as its quoted form).
func newSecret(name string, encodings ...encoding) Secret {
	s := Secret{name: name}
	seen := map[string]bool{}
	for _, e := range encodings {
		if e.text == "" || seen[e.text] {
			continue
		}
		seen[e.text] = true
		s.encodings = append(s.encodings, e)
	}
	return s
}

// Key returns the secret of a host or relay key. key may be typed in any form keys.Normalize accepts (case, dashes,
// spaces, and O, I and L for 0 and 1). The texts checked are the normalized form (keys.Normalize) and the dashed form
// XXX-XXX-XXX, and the key as typed. Each text is checked in upper and lower case, and as the Go quoted string, hex and
// base64 of it. A key that does not normalize is checked as typed only.
func Key(name, key string) Secret {
	texts := []struct{ form, text string }{}
	if n, err := keys.Normalize(key); err == nil {
		texts = append(texts,
			struct{ form, text string }{"normalized", n},
			struct{ form, text string }{"dashed", keys.Format(n)},
		)
	}
	texts = append(texts, struct{ form, text string }{"as given", key})
	var encs []encoding
	for _, t := range texts {
		encs = append(encs,
			encoding{t.form, t.text},
			encoding{t.form + ", lower case", strings.ToLower(t.text)},
		)
		encs = append(encs, textEncodings(t.form, t.text)...)
	}
	return newSecret(name, encs...)
}

// Bytes returns the secret of a binary value: the raw bytes, the bytes as a Go quoted string (the escapes the text
// handler writes for a binary value), the hex (lower and upper case), the base64 (standard and URL, each with and
// without padding), and the decimal list that fmt prints for a byte slice or array, such as [1 2 3].
func Bytes(name string, b []byte) Secret {
	encs := []encoding{
		{"raw bytes", string(b)},
		{"Go quoted string", quoted(string(b))},
		{"hex, lower case", hex.EncodeToString(b)},
		{"hex, upper case", strings.ToUpper(hex.EncodeToString(b))},
		{"base64, standard", base64.StdEncoding.EncodeToString(b)},
		{"base64, standard without padding", base64.RawStdEncoding.EncodeToString(b)},
		{"base64, URL", base64.URLEncoding.EncodeToString(b)},
		{"base64, URL without padding", base64.RawURLEncoding.EncodeToString(b)},
		{"fmt decimal list", fmt.Sprint(b)},
	}
	return newSecret(name, encs...)
}

// Text returns the secret of a text value, such as a payload marker or a forwarded DNS name: the text itself, the text as
// a Go quoted string, and the hex (upper and lower case) and base64 (standard and URL, each with and without padding) of
// the text.
func Text(name, s string) Secret {
	return newSecret(name, append([]encoding{{"text", s}}, textEncodings("text", s)...)...)
}

// quoted returns s as strconv.Quote writes it, without the surrounding quotes. The text handler of log/slog quotes a
// value this way when it holds a space, a quote or a control byte, so a quoted value is found in the output.
func quoted(s string) string {
	q := strconv.Quote(s)
	return q[1 : len(q)-1]
}

// textEncodings returns the hex, base64 and Go-quoted encodings of s, each named after form.
func textEncodings(form, s string) []encoding {
	b := []byte(s)
	return []encoding{
		{form + ", Go quoted string", quoted(s)},
		{form + ", hex, lower case", hex.EncodeToString(b)},
		{form + ", hex, upper case", strings.ToUpper(hex.EncodeToString(b))},
		{form + ", base64, standard", base64.StdEncoding.EncodeToString(b)},
		{form + ", base64, standard without padding", base64.RawStdEncoding.EncodeToString(b)},
		{form + ", base64, URL", base64.URLEncoding.EncodeToString(b)},
		{form + ", base64, URL without padding", base64.RawURLEncoding.EncodeToString(b)},
	}
}

// HostSecrets returns the secrets that a host key and an application key make: the host key in every form, the
// application key, the key pairs and seeds that keys.Derive returns, the LAN key, and the key link that carries the
// host key and the application key. It fails when the host key does not derive.
func HostSecrets(hostKey string, appKey [32]byte) ([]Secret, error) {
	d, err := keys.Derive(hostKey, appKey)
	if err != nil {
		return nil, err
	}
	n, _ := keys.Normalize(hostKey) // Derive normalized the key, so this cannot fail
	lanKey := d.LAN.Reveal()
	return []Secret{
		Key("host key", hostKey),
		Bytes("application key", appKey[:]),
		Bytes("host key pair", d.Host),
		Bytes("host key seed", d.Host.Seed()),
		Bytes("client key pair", d.Client),
		Bytes("client key seed", d.Client.Seed()),
		Bytes("LAN key", lanKey[:]),
		Text("key link", links.KeyLink(links.DefaultBase, n, appKey)),
	}, nil
}

// RelaySecrets returns the secrets that a relay key and an application key make: the relay key in every form, and the
// server and member key pairs and seeds that keys.DeriveRelay returns. It fails when the relay key does not derive.
func RelaySecrets(relayKey string, appKey [32]byte) ([]Secret, error) {
	d, err := keys.DeriveRelay(relayKey, appKey)
	if err != nil {
		return nil, err
	}
	return []Secret{
		Key("relay key", relayKey),
		Bytes("relay server key pair", d.Server),
		Bytes("relay server seed", d.Server.Seed()),
		Bytes("relay member key pair", d.Member),
		Bytes("relay member seed", d.Member.Seed()),
	}, nil
}

// Assert reports through t every secret encoding that output holds, and returns how many it reported. stream names the
// output in the report (for example "host stderr"). A report gives the stream, the line, the secret's name and the
// encoding, and never the value. Each secret and encoding is reported once, at its first line.
func Assert(t TB, stream, output string, secrets ...Secret) int {
	t.Helper()
	found := 0
	for _, s := range secrets {
		for _, e := range s.encodings {
			i := strings.Index(output, e.text)
			if i < 0 {
				continue
			}
			found++
			t.Errorf("logcheck: %s line %d holds %s in %s form", stream, lineAt(output, i), s.name, e.form)
		}
	}
	return found
}

// lineAt returns the 1-based line number of byte offset i in output.
func lineAt(output string, i int) int {
	return strings.Count(output[:i], "\n") + 1
}

// Without returns output with every line that drop reports true for removed. A flow uses it to take out the lines a
// command prints on purpose, such as the key block of holebridge key, and then asserts that the rest holds no secret.
// The line has no trailing newline when drop is called.
func Without(output string, drop func(line string) bool) string {
	var kept []string
	for _, line := range strings.Split(output, "\n") {
		if !drop(line) {
			kept = append(kept, line)
		}
	}
	return strings.Join(kept, "\n")
}

// Lines returns a drop function for Without that is true for a line equal, byte for byte, to one of lines. A line that
// only starts with, ends with or contains one of lines is not matched, so a secret added to a designed line stays in the
// output and is scanned.
func Lines(lines ...string) func(line string) bool {
	set := make(map[string]bool, len(lines))
	for _, l := range lines {
		set[l] = true
	}
	return func(line string) bool { return set[line] }
}
