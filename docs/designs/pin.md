# Design: PIN as a second factor

Status: APPROVED by the owner 2026-12-23, for the first release. Decision: [D46](../decisions.md). Tasks: HoleBridge-5wj.
Needs [host identity pinning](identity-pinning.md) first.

**What it is.** A second secret for a key, never part of its QR code or link. If a link leaks, whoever finds
it still cannot get in.

## On the host

```sh
$ holebridge key --pin              # for the main key
PIN: 4821 9037    (tell it to people yourself; the QR code and link do not carry it)
$ holebridge key add friends --services minecraft --pin
$ holebridge key --no-pin
```

- **8 digits, always drawn by the host.** Digits suit a TV remote. A PIN that a person picks can be guessed.
- `host.json` stores it in plain text next to the key, in the same `0600` file. Hashing 8 digits would hide
  nothing: all of them can be tried in seconds.
- `--pin` again draws a new one. Sessions that are open stay open; each new session needs the new PIN.

## Protocol

1. A host whose key has a PIN sets flag bit 3 in its handshake and sends an empty service list. Bit 3 adds
   no bytes. The LAN addresses are sent as usual.
2. The app checks the host's identity, then sends message 11, `pin` { `pin` string }.
3. Right: the host sends message 8 with the services, and the session goes on. Wrong: message 12, `pinRefused`
   { `wait` uint }, the seconds until the host looks at another PIN.

Until the PIN is right, the host accepts only message 11. Any other message ends the session, and so do 2
minutes without a right PIN. Such a session counts towards the key's session limit.

An app older than this feature shows a host with no services.

## Guessing

The PIN is compared in constant time and can only be tried online. After 5 wrong PINs in a row the host
looks at one PIN per minute for that key, whoever sends it, and a right PIN resets the count. Trying half of
all PINs at that pace takes about 95 years. Wrong PINs are logged as a count, never the digits.

**The cost:** someone who has the key but not the PIN can keep the host in that slow mode, so your own next
session may have to wait or fail. Sessions already open are not affected. The log shows it, and replacing
the key ends it.

## In the app

- A prompt when the host asks: "This server wants a PIN". 8 digits, on the number pad or with the remote.
- The PIN is stored in secure storage with the host, so it is asked once per device.
- New errors: `HB-PIN-REQUIRED`, `HB-PIN-WRONG` (with the wait, when there is one).
- The TV handoff does not carry the PIN. The TV asks for it.

It does not protect against a stolen, unlocked phone: that phone holds the PIN too.

## Tests

| # | Case | Expected |
|---|---|---|
| 1 | The right PIN | Services arrive, streams open |
| 2 | A wrong PIN | Refused; no service name was sent |
| 3 | `open` before the PIN | The session ends |
| 4 | The 6th try after 5 wrong ones | Refused with a wait, even when right |
| 5 | A wrong identity | The app never sends the PIN |
| 6 | Reconnecting | The stored PIN is sent, no prompt |
| 7 | A stream resumed after a network switch | Only after the PIN |
| 8 | Logs | Hold no digit of the PIN |
