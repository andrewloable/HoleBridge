# Design: expiring keys

Status: APPROVED by the owner 2026-12-23, for the first release. Decision: [D45](../decisions.md). Tasks: HoleBridge-sas.
Builds on [scoped keys](scoped-keys.md).

**What it is.** A scoped key that stops working by itself: `holebridge key add guest --services jellyfin
--expires 2d`.

## On the host

- `--expires` takes a duration: `30m`, `2h`, `7d`. It is counted from now.
- `host.json` stores the moment, in UTC: `"expires": "2026-12-25T18:00:00Z"`. Edit it there to extend it.
- `key ls` shows `until 2026-12-25 18:00` in local time, or `expired`.
- An expired key stays in the list until `key rm`, so you can see that it ran out.
- **Only scoped keys expire.** An expired main key would lock you out of your own server. To replace the
  main key, use `key --rotate`.

## What happens at the moment

Within 10 seconds of the time, the host stops that key's DHT server, stops answering it on the LAN, and
closes its sessions, downloads included. Other keys are not touched.

The host compares the wall clock every 10 seconds, not a timer set in advance, so it stays right after the
machine slept or its clock was corrected. A machine without a battery clock can start with a clock that is
behind. A key that already expired could then work until the clock is set, usually within seconds of the
network coming up.

## Protocol and app

No change. The app of a guest whose key ran out reports `HB-LOOKUP-TIMEOUT` ("Host not found"), as for a removed key. That
error's text gains one cause: the key was replaced, removed or has expired. Showing "access until ..." in
the app needs a new handshake field, and can follow if somebody misses it.

## Tests

| # | Case | Expected |
|---|---|---|
| 1 | The clock passes `expires` | The key is no longer served |
| 2 | Sessions open at that moment | Closed; the main key's sessions stay |
| 3 | `key add --expires 2h` | Stores now plus 2 h, in UTC |
| 4 | The host starts with a key already expired | The key is never served |
| 5 | The clock jumps ahead, as after sleep | The key stops within 10 s |
| 6 | `--expires 0`, `-1h` or `soon` | Bad usage, nothing written |
