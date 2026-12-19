package udx

import (
	"bytes"
	"encoding/binary"
	"net"
	"slices"
	"testing"
)

// wrapStream returns a stream on its own socket, connected to a loopback socket that never sends. Nothing
// but the test calls onData or sackRanges on it, so the receive state is exactly what the test sets.
func wrapStream(t *testing.T) *Stream {
	t.Helper()
	sender := loopbackUDP(t)
	conn := loopbackUDP(t)
	sock, err := NewSocket(conn)
	if err != nil {
		t.Fatalf("NewSocket: %v", err)
	}
	t.Cleanup(func() { sock.Close() })
	st := sock.NewStream(2002)
	t.Cleanup(func() { st.Close() })
	if err := st.Connect(1001, sender.LocalAddr().(*net.UDPAddr)); err != nil {
		t.Fatalf("Connect: %v", err)
	}
	return st
}

// setRcvNxt sets the next expected seq under st.mu.
func setRcvNxt(st *Stream, seq uint32) {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.rcvNxt = seq
}

// onDataLocked calls onData with st.mu held, as handle does.
func onDataLocked(st *Stream, seq uint32, typ uint8, payload []byte) {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.onData(seq, typ, payload)
}

// rxSnapshot is the receive state of a stream, copied under st.mu.
type rxSnapshot struct {
	rcvNxt    uint32
	oooSeqs   []uint32
	oooBytes  uint32
	rbufLen   int
	freeSpace uint32
}

func snapshotRx(st *Stream) rxSnapshot {
	st.mu.Lock()
	defer st.mu.Unlock()
	seqs := make([]uint32, 0, len(st.ooo))
	for k := range st.ooo {
		seqs = append(seqs, k)
	}
	slices.Sort(seqs)
	return rxSnapshot{
		rcvNxt:    st.rcvNxt,
		oooSeqs:   seqs,
		oooBytes:  st.oooBytes,
		rbufLen:   len(st.rbuf),
		freeSpace: st.freeSpace(),
	}
}

// dataPayload is the 10-byte DATA payload of the packet with seq, so a read shows which packet arrived.
func dataPayload(seq uint32) []byte {
	return bytes.Repeat([]byte{byte(seq)}, 10)
}

// A packet that arrives early across the wrap is held. With rcvNxt at 0xFFFFFFFE, seq 1 is above it
// in the wrapped order (the next packets are 0xFFFFFFFE, 0xFFFFFFFF, 0, then 1). Once the three before it
// arrive, all four are delivered in order and nothing stays held.
func TestOnDataHoldsEarlyPacketAcrossWrap(t *testing.T) {
	st := wrapStream(t)
	setRcvNxt(st, 0xFFFFFFFE)

	onDataLocked(st, 1, FlagData, dataPayload(1))
	if s := snapshotRx(st); !slices.Equal(s.oooSeqs, []uint32{1}) || s.oooBytes != 10 {
		t.Fatalf("after early seq 1 at rcvNxt 0xFFFFFFFE: held %v with %d bytes, want [1] with 10 bytes",
			s.oooSeqs, s.oooBytes)
	}

	onDataLocked(st, 0xFFFFFFFE, FlagData, dataPayload(0xFFFFFFFE))
	onDataLocked(st, 0xFFFFFFFF, FlagData, dataPayload(0xFFFFFFFF))
	onDataLocked(st, 0, FlagData, dataPayload(0))

	s := snapshotRx(st)
	if s.rcvNxt != 2 {
		t.Fatalf("rcvNxt = %#x after seqs 0xFFFFFFFE..1, want 2", s.rcvNxt)
	}
	if len(s.oooSeqs) != 0 || s.oooBytes != 0 {
		t.Fatalf("held %v with %d bytes after the gap closed, want nothing held", s.oooSeqs, s.oooBytes)
	}

	want := slices.Concat(dataPayload(0xFFFFFFFE), dataPayload(0xFFFFFFFF), dataPayload(0), dataPayload(1))
	got, err := readWithin(t, st, len(want), ioTimeout)
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("read across the wrap: err %v, got %x, want %x", err, got, want)
	}
}

// A stale duplicate just after the wrap is not a future packet. With rcvNxt at 2, seq 0xFFFFFFFF was
// already delivered long ago, so it must not be held, and it must not shrink the window we advertise.
func TestOnDataIgnoresStaleDuplicateAfterWrap(t *testing.T) {
	st := wrapStream(t)
	setRcvNxt(st, 2)

	onDataLocked(st, 0xFFFFFFFF, FlagData, dataPayload(0xFFFFFFFF))

	s := snapshotRx(st)
	if len(s.oooSeqs) != 0 || s.oooBytes != 0 {
		t.Fatalf("stale seq 0xFFFFFFFF held as a future packet: %v with %d bytes, want nothing held",
			s.oooSeqs, s.oooBytes)
	}
	if s.rcvNxt != 2 || s.rbufLen != 0 {
		t.Fatalf("stale seq 0xFFFFFFFF moved the stream: rcvNxt %d, %d bytes buffered, want 2 and 0",
			s.rcvNxt, s.rbufLen)
	}
	if s.freeSpace != recvWindow {
		t.Fatalf("freeSpace = %d after a stale duplicate, want the full window %d", s.freeSpace, recvWindow)
	}
}

// The SACK blocks list held seqs in wrapped order, so a run that crosses the wrap is one block. With
// rcvNxt at 0xFFFFFFF0, the held seqs 0xFFFFFFFE, 0xFFFFFFFF, 0 and 1 form one run from 0xFFFFFFFE to 2.
func TestSackRangesOrderedAcrossWrap(t *testing.T) {
	st := wrapStream(t)
	st.mu.Lock()
	st.rcvNxt = 0xFFFFFFF0
	for _, seq := range []uint32{0xFFFFFFFE, 0xFFFFFFFF, 0, 1} {
		st.ooo[seq] = rxPkt{typ: FlagData, payload: []byte{1}}
		st.oooBytes++
	}
	sack := st.sackRanges()
	st.mu.Unlock()

	if len(sack) != 8 {
		t.Fatalf("sackRanges = %d bytes (%x), want one block of 8 bytes", len(sack), sack)
	}
	start, end := binary.LittleEndian.Uint32(sack), binary.LittleEndian.Uint32(sack[4:])
	if start != 0xFFFFFFFE || end != 2 {
		t.Fatalf("sack block = [%#x, %#x), want [0xfffffffe, 0x2)", start, end)
	}
}
