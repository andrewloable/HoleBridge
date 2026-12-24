//go:build unix

package dhtrpc

import (
	"encoding/binary"
	"syscall"
	"testing"
	"time"
)

// ttlOf returns the IP TTL that the control messages oob carry, or -1 when they carry none. macOS sends the TTL of
// a received datagram as one byte, Linux as an int.
func ttlOf(oob []byte) int {
	cms, err := syscall.ParseSocketControlMessage(oob)
	if err != nil {
		return -1
	}
	for _, c := range cms {
		if c.Header.Level != syscall.IPPROTO_IP || (c.Header.Type != syscall.IP_RECVTTL && c.Header.Type != syscall.IP_TTL) {
			continue
		}
		switch len(c.Data) {
		case 1:
			return int(c.Data[0])
		case 4:
			return int(binary.NativeEndian.Uint32(c.Data))
		}
	}
	return -1
}

// Test case 2: each holepunch datagram leaves the node's socket with its own TTL. A send with the low TTL and one
// with the default TTL arrive in that order, each as one zero byte, from the node's address, with those TTLs. The
// receiver is a plain UDP socket that reports the IP TTL of what it gets (IP_RECVTTL). On the loopback interface the
// TTL is not lowered by a hop, so the value arrives as it was sent.
func TestSendPunchCarriesItsOwnTTL(t *testing.T) {
	node := newNode(t, Config{})
	recv := listen(t)
	raw, err := recv.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		sockErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_RECVTTL, 1)
	}); err != nil || sockErr != nil {
		t.Fatalf("IP_RECVTTL on the receiver: %v, %v", err, sockErr)
	}

	to := addrOf(recv)
	for _, ttl := range []int{punchLowTTL, punchDefaultTTL} {
		var sendErr error
		stubCall(t, "SendPunch", func() { sendErr = node.SendPunch(to, ttl) })
		if sendErr != nil {
			checkImplemented(t, "SendPunch", sendErr)
			t.Fatalf("SendPunch with TTL %d: %v", ttl, sendErr)
		}
	}

	buf := make([]byte, 16)
	oob := make([]byte, 128)
	for _, want := range []int{punchLowTTL, punchDefaultTTL} {
		recv.SetReadDeadline(time.Now().Add(punchWait))
		n, oobn, _, from, err := recv.ReadMsgUDP(buf, oob)
		if err != nil {
			t.Fatalf("the datagram with TTL %d did not arrive: %v", want, err)
		}
		if n != 1 || buf[0] != 0 {
			t.Errorf("datagram = %v, want one zero byte", buf[:n])
		}
		if nodeUDP := nodeAddr(t, node); from.Port != nodeUDP.Port {
			t.Errorf("datagram came from port %d, want the node's port %d", from.Port, nodeUDP.Port)
		}
		if got := ttlOf(oob[:oobn]); got != want {
			t.Errorf("TTL of the datagram = %d, want %d", got, want)
		}
	}
}
