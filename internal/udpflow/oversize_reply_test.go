package udpflow

import (
	"net"
	"os"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// TestOversizeReplyDropped: a reply from the target over maxDatagram is dropped and counted as TooLarge, and
// one at maxDatagram passes. The host's reply path is Table.reply; TestOversizeDatagramDropped covers the other direction.
func TestOversizeReplyDropped(t *testing.T) {
	defer failOnPanic(t)
	target := listen(t)
	send, got := recorder()
	tb := NewTable(config(), send, resolver(target), time.Now)
	t.Cleanup(tb.Close)

	tb.OnFlow(protocol.Flow{Flow: 7, Service: "echo", Payload: []byte("hello")})
	_, from := read(t, target) // the first payload; from is the flow's socket
	write(t, target, make([]byte, maxDatagram+1), from)
	write(t, target, make([]byte, 1201), from)
	write(t, target, make([]byte, maxDatagram), from)
	if s := nextSent(t, got); len(s.payload) != maxDatagram {
		t.Fatalf("send got a %d-byte reply, want the %d-byte one: an oversize reply must not be sent", len(s.payload), maxDatagram)
	}
	if n := tb.Stats().Dropped.TooLarge; n != 2 {
		t.Fatalf("Dropped.TooLarge = %d, want 2", n)
	}
}

// truncConn is a UDP socket as Windows reports a datagram longer than the read buffer: the first Read fills the
// buffer and returns its length together with WSAEMSGSIZE (10040). Later Reads wait until Close.
type truncConn struct {
	net.Conn // nil: only Read, Write and Close are used
	first    sync.Once
	once     sync.Once
	done     chan struct{}
}

func (c *truncConn) Read(b []byte) (int, error) {
	truncated := false
	c.first.Do(func() { truncated = true })
	if truncated {
		for i := range b {
			b[i] = 'x'
		}
		return len(b), &net.OpError{Op: "read", Net: "udp", Err: os.NewSyscallError("wsarecv", syscall.Errno(10040))}
	}
	<-c.done
	return 0, net.ErrClosed
}

func (c *truncConn) Write(b []byte) (int, error) { return len(b), nil }

func (c *truncConn) Close() error {
	c.once.Do(func() { close(c.done) })
	return nil
}

// TestOversizeReplyCountedWhenReadReportsMsgSize: a read that returns the truncated datagram together with an error, as
// Windows does with WSAEMSGSIZE, still counts the reply as TooLarge and does not send it. The fake conn makes this
// run on every OS.
func TestOversizeReplyCountedWhenReadReportsMsgSize(t *testing.T) {
	defer failOnPanic(t)
	cfg := config()
	cfg.Dial = func(network, address string) (net.Conn, error) { return &truncConn{done: make(chan struct{})}, nil }
	send, got := recorder()
	tb := NewTable(cfg, send, func(string) (string, bool) { return "127.0.0.1:9", true }, time.Now)
	t.Cleanup(tb.Close)

	tb.OnFlow(protocol.Flow{Flow: 7, Service: "echo", Payload: []byte("hello")})
	deadline := time.Now().Add(2 * time.Second)
	for tb.Stats().Dropped.TooLarge != 1 {
		if time.Now().After(deadline) {
			t.Fatalf("Dropped.TooLarge = %d after 2 s, want 1", tb.Stats().Dropped.TooLarge)
		}
		time.Sleep(10 * time.Millisecond)
	}
	select {
	case s := <-got:
		t.Fatalf("send got a %d-byte reply, want none", len(s.payload))
	default:
	}
}
