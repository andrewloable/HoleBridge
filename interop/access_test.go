package interop

// Access control between the holebridge command, the running host and the app engine: scoped keys
// (docs/designs/scoped-keys.md), the host's identity (docs/designs/identity-pinning.md) and the PIN of a key
// (docs/designs/pin.md). `CGO_ENABLED=0 go test ./interop/ -run Access` runs them.

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"os/exec"
	"regexp"
	"strings"
	"testing"

	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/links"
)

// run runs one holebridge command on the host's config directory and returns its stdout.
func (h *hostProc) run(t *testing.T, args ...string) string {
	t.Helper()
	cmd := exec.Command(hostBinary(t), append([]string{"--config", h.dir}, args...)...)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("holebridge %s: %v", args[0], err)
	}
	return string(out)
}

// startAccessHost starts a host with two echo services, echo and nas, and the LAN route on, and returns it with the
// ports of the route. A LAN port taken between the pick and the bind is picked again.
func startAccessHost(t *testing.T, bootstrap []string) (*hostProc, lanPorts) {
	t.Helper()
	appKey, hostKey := harnessKeys(t)
	target := fmt.Sprintf("127.0.0.1:%d", StartEchoTCP(t))
	for attempt := 1; ; attempt++ {
		ports := lanFreePorts(t)
		doc, err := json.Marshal(map[string]any{
			"key":      hostKey,
			"services": map[string]any{"echo": map[string]any{"target": target, "kind": "tcp"}, "nas": map[string]any{"target": target, "kind": "tcp"}},
			"lan":      map[string]any{"enabled": true, "discoveryPort": ports.discovery, "port": ports.tcp},
		})
		if err != nil {
			t.Fatal(err)
		}
		h, err := startHostProc(t, bootstrap, string(doc), appKey)
		if err == nil {
			return h, ports
		}
		if !strings.Contains(err.Error(), "HB-LAN-PORT-IN-USE") || attempt == lanStartAttempts {
			t.Fatalf("%v", err)
		}
	}
}

var keyLink = regexp.MustCompile(`https://\S+/k#\S+`)

// connectLink connects the engine with the key link in out, as an app that scanned the QR code does. saved is what the
// app has saved for the host: its LAN block (lan), without which the route is direct, its identity and the PIN.
func connectLink(t *testing.T, e *enginePeer, name, out string, saved map[string]any) peerLine {
	t.Helper()
	key, appKey, err := links.ParseKeyLink(keyLink.FindString(out))
	if err != nil {
		t.Fatalf("the command printed no key link: %v", err)
	}
	cmd := map[string]any{"cmd": "connect", "host": name, "key": key, "appKey": hex.EncodeToString(appKey[:]), "bind": lanLoopback, "ports": []any{}}
	maps.Copy(cmd, saved)
	return e.call(t, cmd, harnessConnectTimeout)
}

// serviceNames returns the names of the services in a connect reply.
func serviceNames(t *testing.T, reply peerLine) string {
	t.Helper()
	var names []string
	for _, p := range reply.Ports {
		names = append(names, p.Service)
	}
	return strings.Join(names, " ")
}

// TestAccess_ScopedKey: a scoped strong key made on a running host opens its service alone, on the direct and the LAN
// route, and stops working when it is removed.
func TestAccess_ScopedKey(t *testing.T) {
	bootstrap := StartTestnet(t)
	host, ports := startAccessHost(t, bootstrap)
	engine := StartEngine(t, bootstrap)
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s %s", loop.Code, loop.Detail)
	}

	added := host.run(t, "key", "add", "friends", "--services", "echo", "--strong")
	if !strings.Contains(added, "change applied to the running host") {
		t.Fatalf("key add did not reach the running host")
	}
	for _, c := range []struct {
		route string
		saved map[string]any
	}{{"direct", nil}, {"lan", map[string]any{"lan": lanConnectBlock(ports)}}} {
		reply := connectLink(t, engine, "guest-"+c.route, added, c.saved)
		if !reply.OK || reply.Route != c.route {
			t.Fatalf("connect with the scoped key: ok %t %s, route %q; want %s", reply.OK, reply.Code, reply.Route, c.route)
		}
		if got := serviceNames(t, reply); got != "echo" {
			t.Errorf("on the %s route the scoped key lists %q, want echo alone", c.route, got)
		}
		open := engine.call(t, map[string]any{"cmd": "open", "port": servicePort(t, reply, "echo")}, harnessIOTimeout)
		if sent := engine.call(t, map[string]any{"cmd": "send", "conn": open.Conn, "data": b64([]byte("hi"))}, harnessIOTimeout); !sent.OK || string(unb64(t, sent.Data)) != "hi" {
			t.Errorf("no echo over the %s route: %s %s", c.route, sent.Code, sent.Detail)
		}
	}
	if st := host.run(t, "status"); strings.Count(st, "friends") != 2 {
		t.Errorf("status does not show both sessions under the key's name:\n%s", st)
	}

	if out := host.run(t, "key", "rm", "friends"); !strings.Contains(out, "change applied to the running host") {
		t.Fatalf("key rm did not reach the running host")
	}
	if st := host.run(t, "status"); !strings.Contains(st, "Sessions: none") {
		t.Errorf("sessions of the removed key are left:\n%s", st)
	}
	if reply := connectLink(t, engine, "guest-again", added, nil); reply.OK {
		t.Error("the removed key still connects")
	}
	if reply := connectLink(t, engine, "owner", host.run(t, "key"), nil); !reply.OK || serviceNames(t, reply) != "echo nas" {
		t.Errorf("the host key: ok %t %s, services %q; want both", reply.OK, reply.Code, serviceNames(t, reply))
	}
}

var pinLine = regexp.MustCompile(`PIN: (\d{4}) (\d{4})\n`)

// TestAccess_IdentityAndPIN: the engine pins the identity that holebridge key shows, holds the host to it on both routes,
// and gets past a PIN only with the one that holebridge key --pin printed.
func TestAccess_IdentityAndPIN(t *testing.T) {
	bootstrap := StartTestnet(t)
	host, ports := startAccessHost(t, bootstrap)
	engine := StartEngine(t, bootstrap)
	if loop := engine.call(t, map[string]any{"cmd": "loopback-lan"}, harnessIOTimeout); !loop.OK {
		t.Fatalf("loopback-lan: %s %s", loop.Code, loop.Detail)
	}
	shown := host.run(t, "key")
	if reply := connectLink(t, engine, "first", shown, nil); !reply.OK {
		t.Fatalf("first contact: %s %s", reply.Code, reply.Detail)
	}
	var identity string
	for _, line := range engine.events {
		var e struct {
			Event, Identity string
			Trusted         bool
		}
		if json.Unmarshal([]byte(line), &e) == nil && e.Event == "identity" && e.Trusted {
			identity = e.Identity
		}
	}
	public, err := hex.DecodeString(identity)
	if err != nil || len(public) != 32 {
		t.Fatalf("the engine reported no identity of the host")
	}
	if want := "Server identity: " + keys.Fingerprint(public); !strings.Contains(shown, want) || !strings.Contains(host.run(t, "status"), want) {
		t.Errorf("holebridge key and status do not show %q", want)
	}

	pin := pinLine.FindStringSubmatch(host.run(t, "key", "--pin"))
	if pin == nil {
		t.Fatal("key --pin printed no PIN")
	}
	for _, route := range []string{"direct", "lan"} {
		saved := func(identity, pin string) map[string]any {
			m := map[string]any{"identity": identity, "pin": pin}
			if route == "lan" {
				m["lan"] = lanConnectBlock(ports)
			}
			return m
		}
		for i, c := range []struct{ identity, pin, code string }{
			{strings.Repeat("ab", 32), pin[1] + pin[2], "HB-IDENTITY-CHANGED"},
			{identity, "", "HB-PIN-REQUIRED"},
			{identity, "0", "HB-PIN-WRONG"},
			{identity, pin[1] + pin[2], ""},
		} {
			reply := connectLink(t, engine, fmt.Sprintf("%s-%d", route, i), shown, saved(c.identity, c.pin))
			if reply.Code != c.code {
				t.Errorf("%s, case %d: code %q, want %q", route, i, reply.Code, c.code)
			}
			if c.code == "" && (reply.Route != route || serviceNames(t, reply) != "echo nas") {
				t.Errorf("%s: route %q, services %q; want both services", route, reply.Route, serviceNames(t, reply))
			}
			if c.code != "" && len(reply.Services) != 0 {
				t.Errorf("%s, case %d: a refused connect lists services", route, i)
			}
		}
	}
	if out := host.run(t, "key", "--no-pin"); !strings.Contains(out, "change applied to the running host") {
		t.Error("key --no-pin did not reach the running host")
	}
	if reply := connectLink(t, engine, "last", shown, nil); !reply.OK {
		t.Errorf("without the PIN again: %s", reply.Code)
	}
}
