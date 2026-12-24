//go:build windows

package dhtrpc

import (
	"net"
	"syscall"
)

// ipTTL returns the IP TTL that the socket of conn sends with.
func ipTTL(conn *net.UDPConn) (int, error) {
	var ttl int
	err := sockControl(conn, func(fd uintptr) (err error) {
		ttl, err = syscall.GetsockoptInt(syscall.Handle(fd), syscall.IPPROTO_IP, syscall.IP_TTL)
		return err
	})
	return ttl, err
}

// setIPTTL sets the IP TTL that the socket of conn sends with.
func setIPTTL(conn *net.UDPConn, ttl int) error {
	return sockControl(conn, func(fd uintptr) error {
		return syscall.SetsockoptInt(syscall.Handle(fd), syscall.IPPROTO_IP, syscall.IP_TTL, ttl)
	})
}
