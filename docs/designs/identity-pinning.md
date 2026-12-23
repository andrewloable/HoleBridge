# Design: host identity pinning

Status: APPROVED by the owner 2026-12-23, for the first release. Decision: [D47](../decisions.md). Tasks: HoleBridge-gxz.

**The problem.** Everyone who holds a key can compute the *host's* key pair from it. Someone you gave a key
to could run a fake server under that key, and your apps might reach the fake one first.

**What it is.** The server gets a permanent identity of its own, which no key reveals. An app remembers it
on first contact and refuses a server that cannot prove it, as SSH does with `known_hosts`.

## On the host

- `identity.key` in the config directory, mode `0600`: a random Ed25519 seed as 64 hex digits, made on the
  first start. It does not change when a key rotates.
- One identity per host, the same for the main key and all scoped keys.
- Moving to a new machine: copy the whole config directory. Without `identity.key`, every app warns once.
- `holebridge key` and `holebridge status` print the fingerprint: the first 80 bits of the SHA-256 of the
  public key, as `7KQM-4X9T-R2WD-8HPA`.

## Protocol

Flag bit 4, reserved for this. The app sets it in every handshake. A host that sees it sets it too and
adds two fields at the end of its handshake: `identity` (32 bytes, the public key) and `proof` (64 bytes).

    proof = Ed25519 signature over "holebridge identity v1" || the session's Noise handshake hash

The hash differs for every session, so a recorded proof is worthless in another one. The LAN and the direct
route both have it. An app or host without the feature sees no new bytes.

## In the app

| The app has pinned | The host sends | Result |
|---|---|---|
| nothing | a valid proof | Pin it and go on |
| nothing | no proof (an older host) | Go on, pin nothing |
| an identity | the same, valid | Go on |
| an identity | another one, or none | Stop: `HB-IDENTITY-CHANGED` |
| anything | a proof that does not verify | Stop: `HB-IDENTITY-CHANGED` |

The engine checks before it uses the service list, opens a stream or sends a PIN. Dart keeps the pin in
secure storage with the host, and passes it in `connect`.

**The warning** says: "This is not the server you used before. If you reinstalled HoleBridge or replaced the
server, that is expected. If not, somebody may be pretending to be it." It shows both fingerprints and where
to read the real one (`holebridge key` on the server). **Stop** is the default; **Trust the new server**
replaces the pin.

## What it does not do

The first contact is trusted without proof. Someone who runs a fake server before your app ever connected
wins that app. Comparing the fingerprint once, on the host's screen in the app, closes that.

A TV that got the host by handoff pins on its own first contact.

## Turned down

- **The fingerprint in the QR code and link:** it would close the first contact as well, but makes every link
  longer and breaks links already shared. It can be added later without changing the proof.

## Tests

| # | Case | Expected |
|---|---|---|
| 1 | The host's proof | Verifies over that session's handshake hash |
| 2 | Restart | Same identity; the file is `0600` |
| 3 | First contact | Pinned |
| 4 | Another identity later | Refused, before any stream or PIN |
| 5 | A proof from another session | Refused |
| 6 | A pinned host that sends no proof | Refused |
| 7 | An app or host without the feature | Connects as today |
| 8 | The warning | Both fingerprints; Stop is the default; trusting replaces the pin |
