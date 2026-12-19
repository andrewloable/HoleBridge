package hyperdht

import "testing"

// A forced server (ForceRelayForTest) runs no hole-punch responder, so a client that punches gets no direct path: its
// stream is claimed only by its relay pairing. An unforced server keeps its responder.
func TestForcedServerRunsNoPuncher(t *testing.T) {
	for _, tc := range []struct {
		name   string
		forced bool
	}{{"forced", true}, {"unforced", false}} {
		t.Run(tc.name, func(t *testing.T) {
			tn := startTestnet(t, 10)
			host := testKeyPair(3)
			hideRemoteAddress(t, tn.Nodes[0]) // the reply carries a holepunch id, as a firewalled node's does
			tn.Nodes[0].forceRelay = tc.forced
			relayKey := testKeyPair(9).Public
			srv := newServer(t, tn.Nodes[0], ServerOptions{RelayThrough: func(bool) *[32]byte { return &relayKey }})
			listenOn(t, srv, host)
			ans, ok := sendHandshake(t, tn, host.Public, testKeyPair(5))
			if !ok || ans.payload.Holepunch == nil {
				t.Fatal("the server gave no holepunch id in its reply")
			}
			srv.mu.Lock()
			slot := srv.holepunches[ans.payload.Holepunch.ID]
			hasPuncher := slot != nil && slot.p != nil
			srv.mu.Unlock()
			if slot == nil {
				t.Fatal("the server kept no holepunch slot for the handshake")
			}
			if hasPuncher == tc.forced {
				t.Errorf("forced = %v but hasPuncher = %v: a forced server must run no puncher, an unforced one must", tc.forced, hasPuncher)
			}
		})
	}
}
