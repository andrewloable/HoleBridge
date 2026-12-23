package host

import (
	"crypto/subtle"
	"errors"
	"time"

	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// The PIN of a key (docs/designs/pin.md): a session of a key that has one gets no service before the app has sent it.
const (
	// pinTries is how many wrong PINs in a row a key takes before the host looks at only one PIN per pinPause for it.
	pinTries = 5
	pinPause = time.Minute
)

// pinLimit is how long a session may go without the right PIN. A test shortens it.
var pinLimit = 2 * time.Minute

// errNoPIN is the end of a session that did not send the right PIN in time.
var errNoPIN = errors.New("host: no right PIN in time")

// setPIN gives ep the PIN of a config. The caller holds Host.mu.
func (ep *endpoint) setPIN(pin string) {
	if pin != ep.pin {
		ep.pin, ep.pinFails, ep.pinNext = pin, 0, time.Time{}
	}
}

// wantsPIN reports whether a session of ep starts with a PIN.
func (h *Host) wantsPIN(ep *endpoint) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return ep.pin != ""
}

// tryPIN looks at one PIN for ep. When it is refused, wait is the seconds until the host looks at the next one: after
// pinTries wrong ones in a row, whoever sent them, that is one per pinPause, and until then the right one is refused
// too. The log gets the count, never the digits.
func (h *Host) tryPIN(ep *endpoint, pin string) (ok bool, wait uint64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	now := h.clock()
	left := func() uint64 { return uint64((ep.pinNext.Sub(now) + time.Second - 1) / time.Second) }
	if now.Before(ep.pinNext) {
		return false, left()
	}
	if subtle.ConstantTimeCompare([]byte(pin), []byte(ep.pin)) == 1 {
		ep.pinFails = 0
		return true, 0
	}
	ep.pinFails++
	h.log.Warn("HB-PIN-WRONG", "key", ep.name, "in_a_row", ep.pinFails)
	if ep.pinFails < pinTries {
		return false, 0
	}
	ep.pinNext = now.Add(pinPause)
	return false, left()
}

// lock makes the session wait for its PIN, for pinLimit at most.
func (l *link) lock() {
	l.locked.Store(true)
	timer := time.AfterFunc(pinLimit, func() {
		if l.locked.Load() {
			l.end(errNoPIN)
		}
	})
	go func() {
		<-l.done
		timer.Stop()
	}()
}

// unlock answers the app's PIN: with the services when it is right, and with the wait when it is not.
func (l *link) unlock(pin string) error {
	ok, wait := l.h.tryPIN(l.ep, pin)
	if !ok {
		return l.Send(protocol.PINRefused{Wait: wait})
	}
	l.openMu.Lock()
	defer l.openMu.Unlock()
	l.locked.Store(false)
	return l.Send(protocol.Services{Services: l.h.servicesList(l.ep)})
}
