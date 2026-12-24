/* VPN mode's network stack, for Android and iOS (holebridge_tun.c). */

#ifndef HOLEBRIDGE_TUN_H
#define HOLEBRIDGE_TUN_H

/*
 * Starts the stack on tun_fd, with the engine's SOCKS5 front on
 * 127.0.0.1:socks_port. Returns 0, or a negative errno: -EALREADY while a stack
 * runs. The caller owns tun_fd. The stack makes it non-blocking and never closes
 * it, so the caller closes it after holebridge_tun_stop returns.
 *
 * On Android a read from tun_fd is one IP packet. On iOS each packet has the
 * 4-byte address family of a utun socket before it.
 */
int holebridge_tun_start (int tun_fd, int socks_port, int mtu);

/* Stops the stack and waits until it is gone. Does nothing when none runs. */
void holebridge_tun_stop (void);

#endif /* HOLEBRIDGE_TUN_H */
