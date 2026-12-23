package cli

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/links"
)

const scopedHostJSON = `{"key":"7KQ-M4X-9TR","services":{"web":{"target":"127.0.0.1:80"},"ssh":{"target":"127.0.0.1:22"}}}`

// docs/designs/scoped-keys.md, On the host: add prints the new key, its QR code and its link, whose application key is
// the key's own and never the deployment's; show prints them again.
func TestKeyAddPrintsAKeyOfItsOwn(t *testing.T) {
	dir := t.TempDir()
	writeHostJSON(t, dir, scopedHostJSON)
	run("--config", dir, "key") // creates app.key
	deployment, err := config.LoadAppKey(dir)
	if err != nil {
		t.Fatal(err)
	}

	code, stdout, stderr := run("--config", dir, "key", "add", "friends", "--services", "web,ssh")
	if code != 0 {
		t.Fatalf("exit code = %d, want 0 (stderr %q)", code, stderr)
	}
	k := loadHostJSON(t, dir).Keys["friends"]
	appKey, err := keys.ParseAppKey(k.AppKey)
	if err != nil {
		t.Fatalf("the stored application key does not parse: %v", err)
	}
	if appKey == deployment {
		t.Error("the scoped key carries the deployment's application key")
	}
	if !strings.HasPrefix(stdout, "Key \"friends\" opens: web, ssh\n") || !strings.Contains(stdout, "Key: "+keys.Format(k.Key)+"\n") ||
		qrBlockLines(stdout) < 11 || keyLinkIn(stdout) != links.KeyLink(links.DefaultBase, k.Key, appKey) {
		t.Error("key add does not print the services, the key, the QR code and the link")
	}
	if _, again, _ := run("--config", dir, "key", "show", "friends"); again != stdout {
		t.Error("key show prints something else than key add did")
	}

	run("--config", dir, "key", "add", "office", "--services", "web", "--strong")
	if n := len(loadHostJSON(t, dir).Keys["office"].Key); n != keys.StrongLen {
		t.Errorf("--strong made a key of %d symbols", n)
	}
	code, stdout, _ = run("--config", dir, "key", "ls")
	if want := "main     every service\nfriends  web, ssh\noffice   web\n"; code != 0 || stdout != want {
		t.Errorf("key ls (exit %d) = %q, want %q", code, stdout, want)
	}

	// A service that goes leaves the keys too, so a later one of the same name is not opened by itself.
	if code, stdout, _ = run("--config", dir, "service", "rm", "web"); code != 0 || !strings.Contains(stdout, "taken out of the keys: friends, office") {
		t.Errorf("service rm (exit %d) does not say which keys lost the service: %q", code, stdout)
	}
	if _, stdout, _ = run("--config", dir, "key", "ls"); stdout != "main     every service\nfriends  ssh\noffice   no service\n" {
		t.Errorf("key ls after service rm = %q", stdout)
	}

	if code, _, _ = run("--config", dir, "key", "rm", "friends"); code != 0 {
		t.Errorf("key rm: exit code = %d", code)
	}
	if _, ok := loadHostJSON(t, dir).Keys["friends"]; ok {
		t.Error("key rm left the key in host.json")
	}
}

// Mistakes write nothing and never print a word that could be a key.
func TestKeyAddRefusals(t *testing.T) {
	dir := t.TempDir()
	writeHostJSON(t, dir, scopedHostJSON)
	run("--config", dir, "key", "add", "friends", "--services", "web")
	before := hostFile(t, dir)
	for _, c := range []struct {
		name string
		args []string
		exit int
		want string
	}{
		{"no services", []string{"add", "x"}, 2, "HB-USAGE"},
		{"named main", []string{"add", "main", "--services", "web"}, 2, "HB-USAGE"},
		{"unknown service", []string{"add", "x", "--services", "web,nas"}, 1, "HB-UNKNOWN-SERVICE"},
		{"name taken", []string{"add", "friends", "--services", "web"}, 1, "HB-KEY-EXISTS"},
		{"rm unknown", []string{"rm", "x"}, 1, "HB-UNKNOWN-KEY"},
		{"rm main", []string{"rm", "main"}, 2, "HB-USAGE"},
		{"a key as the name", []string{"show", "7KQM4X9TR"}, 1, "HB-UNKNOWN-KEY"},
	} {
		code, stdout, stderr := run(append([]string{"--config", dir, "key"}, c.args...)...)
		if code != c.exit || !strings.Contains(stderr, c.want) {
			t.Errorf("%s: exit %d, stderr %q; want exit %d and %s", c.name, code, stderr, c.exit, c.want)
		}
		if strings.Contains(stdout+stderr, "7KQM4X9TR") {
			t.Errorf("%s: a key typed in the name slot is printed", c.name)
		}
	}
	if hostFile(t, dir) != before {
		t.Error("a refused command changed host.json")
	}
}

// hostFile returns the text of host.json in dir.
func hostFile(t *testing.T, dir string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(dir, "host.json"))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// docs/designs/expiring-keys.md, cases 3 and 6.
func TestKeyAddExpires(t *testing.T) {
	dir := t.TempDir()
	writeHostJSON(t, dir, scopedHostJSON)
	start := time.Now()
	code, stdout, stderr := run("--config", dir, "key", "add", "guest", "--services", "web", "--expires", "2h")
	if code != 0 {
		t.Fatalf("exit code = %d (stderr %q)", code, stderr)
	}
	got := loadHostJSON(t, dir).Keys["guest"].Expires
	if d := got.Sub(start); d < 2*time.Hour-2*time.Second || d > 2*time.Hour+time.Minute {
		t.Errorf("expires in %v, want 2h", d)
	}
	if !regexp.MustCompile(`"expires": "\S+Z"`).MatchString(hostFile(t, dir)) {
		t.Error("host.json does not hold the time in UTC")
	}
	if want := "until " + got.Local().Format("2006-01-02 15:04"); !strings.Contains(stdout, want) {
		t.Errorf("key add does not say %q", want)
	}
	run("--config", dir, "key", "add", "week", "--services", "web", "--expires", "7d")
	if d := loadHostJSON(t, dir).Keys["week"].Expires.Sub(start); d.Round(time.Hour) != 7*24*time.Hour {
		t.Errorf("7d is %v", d)
	}
	before := hostFile(t, dir)
	for _, bad := range []string{"0", "0d", "-1h", "-2d", "soon", "d", "99999999999d", "36501d", "1ns"} {
		if code, _, _ := run("--config", dir, "key", "add", "x", "--services", "web", "--expires="+bad); code != 2 {
			t.Errorf("--expires %s: exit %d, want 2", bad, code)
		}
	}
	if hostFile(t, dir) != before {
		t.Error("a refused --expires changed host.json")
	}
	if got := scopeLine(config.ScopedKey{Services: []string{"web"}, Expires: start}, start); got != "web (expired)" {
		t.Errorf("an expired key is listed as %q", got)
	}
}

var pinShown = regexp.MustCompile(`(?m)^PIN: (\d{4}) (\d{4})$`)

// docs/designs/pin.md, On the host: the host draws the PIN, prints it once, and says elsewhere only that there is one.
func TestKeyPIN(t *testing.T) {
	dir := t.TempDir()
	writeHostJSON(t, dir, scopedHostJSON)
	drawn := func(args ...string) string {
		t.Helper()
		code, stdout, stderr := run(append([]string{"--config", dir}, args...)...)
		m := pinShown.FindStringSubmatch(stdout)
		if code != 0 || m == nil {
			t.Fatalf("%v: exit code %d, want 0 and a PIN of 8 digits (stderr %q)", args, code, stderr)
		}
		return m[1] + m[2]
	}
	first := drawn("key", "--pin")
	if got := loadHostJSON(t, dir).PIN; got != first {
		t.Error("host.json does not hold the PIN that was printed")
	}
	if second := drawn("key", "--pin"); second == first {
		t.Error("key --pin again drew the same PIN")
	}
	guest := drawn("key", "add", "friends", "--services", "web", "--pin")
	if got := loadHostJSON(t, dir).Keys["friends"].PIN; got != guest {
		t.Error("host.json does not hold the scoped key's PIN")
	}

	host := loadHostJSON(t, dir).PIN
	for _, args := range [][]string{{"key"}, {"key", "show", "friends"}, {"key", "ls"}} {
		_, stdout, _ := run(append([]string{"--config", dir}, args...)...)
		if !strings.Contains(stdout, "PIN") || strings.Contains(stdout, host) || strings.Contains(stdout, guest) || pinShown.MatchString(stdout) {
			t.Errorf("%v must say that there is a PIN, and not which", args)
		}
	}
	if code, _, _ := run("--config", dir, "key", "--no-pin"); code != 0 || loadHostJSON(t, dir).PIN != "" {
		t.Error("key --no-pin left the PIN")
	}
	for _, args := range [][]string{{"key", "--pin", "--no-pin"}, {"key", "--pin", "--rotate"}, {"key", "--pin", "12345678"}} {
		if code, _, _ := run(append([]string{"--config", dir}, args...)...); code == 0 {
			t.Errorf("%v was taken", args)
		}
	}
}
