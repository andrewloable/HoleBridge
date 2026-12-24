package host

import (
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"maps"
	"slices"
	"sync"
	"time"

	"github.com/andrewloable/HoleBridge/internal/config"
	"github.com/andrewloable/HoleBridge/internal/keys"
	"github.com/andrewloable/HoleBridge/internal/lan"
	"github.com/andrewloable/HoleBridge/pears/hyperdht"
	"github.com/andrewloable/HoleBridge/pears/noise"
	"github.com/andrewloable/HoleBridge/pears/secretstream"
)

// endpoint is one key the host serves: the host key, or a scoped key (docs/designs/scoped-keys.md). Each has its own
// key pairs, its own DHT server and its own sessions. srv, conns, scope and the PIN fields are guarded by Host.mu; the rest never
// changes, so a changed key is a new endpoint. When a scoped key ends is not kept here: applyScoped reads it from the
// config.
type endpoint struct {
	name      string        // config.MainKey, or the scoped key's name
	key       string        // the canonical key: a secret, kept to see whether a reload changed it
	appKey    [32]byte      // the application key it was derived with: a secret
	kp        noise.KeyPair // the host key pair its server listens under
	clientPub [32]byte      // the one key its firewall admits
	probe     [32]byte      // the LAN probe key: a secret

	srv   *hyperdht.Server            // the server that serves now; nil while it does not listen
	conns map[*hyperdht.Conn]struct{} // the live connections: one session each
	scope map[string]bool             // the services it opens; nil opens every one

	pin      string    // the PIN a session needs, or empty: a secret (pin.go)
	pinFails int       // the wrong PINs in a row
	pinNext  time.Time // when the host looks at the next PIN, once pinFails has reached pinTries
}

// newEndpoint derives the key pairs of one key. It takes up to a second and 64 MiB, so keys are derived one at a time.
func newEndpoint(name, key string, appKey [32]byte, pin string, scope map[string]bool) (*endpoint, error) {
	d, err := keys.Derive(key, appKey)
	if err != nil {
		return nil, err
	}
	ep := &endpoint{name: name, key: key, appKey: appKey, pin: pin, probe: d.LAN.Reveal(), conns: map[*hyperdht.Conn]struct{}{}, scope: scope}
	copy(ep.kp.Public[:], d.Host.Public().(ed25519.PublicKey))
	copy(ep.kp.Secret[:], d.Host)
	copy(ep.clientPub[:], d.Client.Public().(ed25519.PublicKey))
	return ep, nil
}

// scopeOf returns the scope of a scoped key. It is never nil, so a key left with no service opens none.
func scopeOf(services []string) map[string]bool {
	scope := make(map[string]bool, len(services))
	for _, name := range services {
		scope[name] = true
	}
	return scope
}

// opens reports whether ep opens the service name. The caller holds Host.mu.
func (ep *endpoint) opens(name string) bool {
	return ep.scope == nil || ep.scope[name]
}

// endpointsLocked returns the endpoints, the host key first. The caller holds Host.mu.
func (h *Host) endpointsLocked() []*endpoint {
	out := []*endpoint{h.main}
	for _, name := range slices.Sorted(maps.Keys(h.scoped)) {
		out = append(out, h.scoped[name])
	}
	return out
}

// LANKeys returns the keys the LAN route serves now, the host key first. The LAN listener and responder ask for them
// at each connection and probe, so a reload needs no new listener.
func (h *Host) LANKeys() []lan.Key {
	h.mu.Lock()
	defer h.mu.Unlock()
	var out []lan.Key
	for _, ep := range h.endpointsLocked() {
		out = append(out, lan.Key{Host: ep.kp, Admit: func(remote [32]byte) bool { return remote == ep.clientPub }, Probe: ep.probe})
	}
	return out
}

// expiryEvery is how often the host looks for scoped keys that have expired. It compares the wall clock each time, where
// a timer set in advance would be wrong after the machine slept or its clock was set. A test shortens it.
var expiryEvery = 10 * time.Second

// Run listens on the DHT under the host key pair, then under each scoped key's, and serves sessions until ctx is done.
// It returns nil when ctx is done and an error when a server cannot listen. No internet is not such an error: the server
// announces its key once there is one (serverOptions).
func (h *Host) Run(ctx context.Context) error {
	h.lifeMu.Lock()
	h.ctx = ctx
	err := h.listen(ctx, h.main)
	if err == nil {
		h.log.Info("listening")
		err = h.applyScoped(ctx, h.wanted)
	}
	h.lifeMu.Unlock()
	tick := time.NewTicker(expiryEvery)
	defer tick.Stop()
	for err == nil && ctx.Err() == nil {
		select {
		case <-ctx.Done():
		case <-tick.C:
			h.expire(ctx)
		}
	}
	h.lifeMu.Lock()
	h.stop()
	h.lifeMu.Unlock()
	if err != nil && ctx.Err() == nil {
		return fmt.Errorf("host: listen: %w", err)
	}
	return nil
}

// listen makes ep listen on a new server that admits its client key. The caller holds lifeMu.
func (h *Host) listen(ctx context.Context, ep *endpoint) error {
	srv := h.dht.CreateServer(h.serverOptions(ep))
	if err := srv.Listen(ctx, ep.kp); err != nil {
		srv.Close()
		return err
	}
	h.mu.Lock()
	ep.srv = srv
	h.mu.Unlock()
	go h.acceptLoop(ep, srv)
	return nil
}

// applyScoped makes the scoped keys that serve the ones in want. A key that is gone or changed stops first, and its
// sessions close. A key that stays takes its new scope and PIN. A new one is derived, and serves the LAN route at once and
// the DHT when its server listens; the servers listen side by side, since each waits for the network. The caller
// holds lifeMu. Before Run and after stop nothing listens, and want only replaces the keys Run will serve. A key whose
// time has passed counts as gone.
func (h *Host) applyScoped(ctx context.Context, all map[string]config.ScopedKey) error {
	h.wanted = all
	want := maps.Clone(all)
	now := h.clock()
	maps.DeleteFunc(want, func(_ string, k config.ScopedKey) bool { return k.Expired(now) })
	h.mu.Lock()
	running := h.main.srv != nil
	var gone []*endpoint
	for name, ep := range h.scoped {
		w, ok := want[name]
		if ok && w.Key == ep.key && w.AppKey == keys.FormatAppKey(ep.appKey) {
			ep.scope = scopeOf(w.Services)
			ep.setPIN(w.PIN)
			continue
		}
		delete(h.scoped, name)
		gone = append(gone, ep)
	}
	h.mu.Unlock()
	for _, ep := range gone {
		h.drop(ep)
	}
	if !running {
		return nil
	}

	var wg sync.WaitGroup
	fails := make(chan error, len(want))
	for _, name := range slices.Sorted(maps.Keys(want)) {
		h.mu.Lock()
		ep := h.scoped[name]
		listening := ep != nil && ep.srv != nil
		h.mu.Unlock()
		if listening {
			continue
		}
		if ep == nil {
			appKey, err := keys.ParseAppKey(want[name].AppKey)
			if err != nil {
				return err
			}
			if ep, err = newEndpoint(name, want[name].Key, appKey, want[name].PIN, scopeOf(want[name].Services)); err != nil {
				return err
			}
			h.mu.Lock()
			h.scoped[name] = ep
			h.mu.Unlock()
		}
		wg.Go(func() {
			if err := h.listen(ctx, ep); err != nil {
				fails <- err
			}
		})
	}
	wg.Wait()
	close(fails)
	return <-fails // nil when none failed
}

// expire stops the scoped keys whose time has come.
func (h *Host) expire(ctx context.Context) {
	h.lifeMu.Lock()
	defer h.lifeMu.Unlock()
	h.mu.Lock()
	due := false
	for name := range h.scoped {
		due = due || h.wanted[name].Expired(h.clock())
	}
	h.mu.Unlock()
	if !due {
		return
	}
	h.log.Info("a scoped key expired")
	if err := h.applyScoped(ctx, h.wanted); err != nil {
		h.log.Warn("scoped keys", "err", err)
	}
}

// serverOptions returns the options of the server that listens for ep and admits its client key. The server has
// a relayThrough policy only when host.json has a relay (docs/architecture.md, Relay route): the policy offers the relay
// when a dial is forced or this host's own NAT is randomized, and reads that NAT from the DHT at each call.
func (h *Host) serverOptions(ep *endpoint) hyperdht.ServerOptions {
	opts := hyperdht.ServerOptions{
		Firewall:  func(remote [32]byte, _ hyperdht.HandshakePayload) bool { return h.refuse(ep, remote) },
		Keepalive: keepalive,
		// without internet the LAN route still serves, so the host goes on and keeps trying
		AnnounceFailed: func(err error) { h.log.Warn("not on the internet yet, trying again", "err", err) },
	}
	if h.relayServer != nil {
		opts.RelayThrough = RelayThrough(h.relayServer, h.dht.NAT)
	}
	return opts
}

// stop ends the listening: every server closes, and so do the sessions. The caller holds lifeMu.
func (h *Host) stop() {
	h.mu.Lock()
	eps := h.endpointsLocked()
	h.mu.Unlock()
	for _, ep := range eps {
		h.drop(ep)
	}
}

// drop ends the serving of ep: its server closes, and so do its sessions, on both routes.
func (h *Host) drop(ep *endpoint) {
	h.mu.Lock()
	srv := ep.srv
	ep.srv = nil
	conns := slices.Collect(maps.Keys(ep.conns))
	h.mu.Unlock()
	if srv != nil {
		srv.Close()
	}
	for _, c := range conns {
		c.Destroy()
	}
}

// acceptLoop serves the connections srv accepts for ep, until srv closes. A connection that arrives once srv no longer
// serves is destroyed.
func (h *Host) acceptLoop(ep *endpoint, srv *hyperdht.Server) {
	for {
		accepted, err := srv.Accept()
		if err != nil {
			return // srv closed: Run stopped, or a reload dropped the key
		}
		conn := accepted.Conn
		if !h.trackServing(ep, srv, conn) {
			conn.Destroy()
			return
		}
		if h.streamOptions != nil {
			h.streamOptions(secretstream.Options{Keepalive: conn.Keepalive()})
		}
		relayed := accepted.Relayed()
		go func() {
			if err := h.serve(ep, conn, false, relayed); err != nil {
				h.log.Debug("session ended", "err", err)
			}
		}()
	}
}

// refuse is the firewall of ep. It refuses every key but its client key, and that key once it has SessionsPerKey live
// sessions (docs/architecture.md, Limits). A refused handshake gets no reply.
func (h *Host) refuse(ep *endpoint, remote [32]byte) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if remote != ep.clientPub {
		return true
	}
	if len(ep.conns) >= h.limits.SessionsPerKey {
		h.log.Warn("HB-LIMIT-REACHED", "limit", "sessionsPerKey")
		return true
	}
	return false
}

// trackServing records c as a live connection of ep when srv is still the server that serves it. It reports false
// when srv is no longer serving, and then records nothing.
func (h *Host) trackServing(ep *endpoint, srv *hyperdht.Server, c *hyperdht.Conn) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if ep.srv != srv {
		return false
	}
	ep.conns[c] = struct{}{}
	return true
}

// admit finds the endpoint that admits s, a LAN stream, and records s as its live connection in the same step, so
// that a reload which drops the key cannot miss it. It returns nil when no key admits s, or its session limit is full.
func (h *Host) admit(s *secretstream.Stream) *endpoint {
	h.mu.Lock()
	defer h.mu.Unlock()
	for _, ep := range h.endpointsLocked() {
		if s.RemotePublicKey() != ep.clientPub {
			continue
		}
		if len(ep.conns) >= h.limits.SessionsPerKey {
			h.log.Warn("HB-LIMIT-REACHED", "limit", "sessionsPerKey")
			return nil
		}
		ep.conns[s] = struct{}{}
		return ep
	}
	return nil
}

// untrack forgets a connection of ep that ended.
func (h *Host) untrack(ep *endpoint, c *hyperdht.Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(ep.conns, c)
}

// errNoConfigDir is Reload's error on a host that was not given a config directory.
var errNoConfigDir = errors.New("host: no config directory to reload from")
