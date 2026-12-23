package host

import "github.com/andrewloable/HoleBridge/internal/config"

// Reload re-reads host.json from Options.Dir and applies it to the running host (docs/cli.md, hosting). Added
// services become available. Removed services reject new opens and keep their open streams. Changed targets
// apply to new streams. A changed key re-listens under the new key and closes the old sessions, and a changed PIN counts from the next session on; scoped keys come and go
// the same way (applyScoped). Every live session is then sent a services message (docs/architecture.md, message 8). It runs when service add or rm
// reaches the control socket; SIGHUP runs it too once the host command wires it.
//
// The file is read and checked before anything changes, so a bad host.json leaves the host as it was. The LAN
// route, the limits and the relay key are read at start and do not change here: the DHT node's default key pair is
// set when the node is made, so a relay change takes a restart.
func (h *Host) Reload() error {
	if h.dir == "" {
		return errNoConfigDir
	}
	h.lifeMu.Lock()
	defer h.lifeMu.Unlock()

	cfg, err := config.Load(h.dir)
	if err != nil {
		return err
	}
	names, services, err := buildServices(cfg)
	if err != nil {
		return err
	}
	if cfg.Key != h.main.key {
		if err := h.rekey(cfg.Key, cfg.PIN); err != nil {
			return err
		}
	}

	h.mu.Lock()
	h.names, h.services = names, services
	h.main.setPIN(cfg.PIN)
	h.mu.Unlock()
	scopedErr := h.applyScoped(h.ctx, cfg.Keys)

	// The lists are taken after the services change, so every session gets the new one: a session whose handshake
	// is still to go out takes it from the host, and an open one is pushed it here.
	for _, l := range h.liveLinks() {
		l.addUDP()
		l.pushServices()
	}
	return scopedErr
}

// rekey moves the host to a new host key. A running host listens under the new key first, so when that fails the old
// key keeps serving; then the old key stops and its sessions close. The caller holds lifeMu.
func (h *Host) rekey(key, pin string) error {
	ep, err := newEndpoint(config.MainKey, key, h.appKey, pin, nil)
	if err != nil {
		return err
	}
	h.mu.Lock()
	old := h.main
	running := old.srv != nil
	h.mu.Unlock()
	if running {
		if err := h.listen(h.ctx, ep); err != nil {
			return err
		}
	}
	h.mu.Lock()
	h.main = ep
	h.mu.Unlock()
	h.drop(old)
	return nil
}
