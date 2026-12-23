# Design: strong keys

Status: APPROVED by the owner 2026-12-23, for the first release. Decision: [D48](../decisions.md). Tasks: HoleBridge-t1q.

**What it is.** A key of 18 symbols (90 random bits) instead of 9 (45), for a host that wants no guessing
risk even if its application key leaks. Nobody has to use it.

```sh
$ holebridge key --rotate --strong
Key: 7KQ-M4X-9TR-2WD-8HP-A3F
$ holebridge key add office --services files --strong
```

- **Nine stays the default.** `key --rotate` keeps the length the key has.
- **Same alphabet, same forgiving input, same derivation.** The 18 symbols go into Argon2id where the 9 went.
  Existing keys and their vectors do not change; new vectors are added for 18.
- **Exactly 9 or 18.** Any other length is `HB-KEY-INVALID`, so a key typed only in part is reported at once
  (unless exactly half of it was typed, which reads as another key and ends in "no host found").
- **Shown in six groups of three.** On a narrow screen, as two lines of three groups.
- **QR code and link** carry the 18 symbols where the 9 were. The link grows by 9 characters.
- **Typing** 18 symbols with a TV remote is slow. The TV handoff avoids it.
- **Relay keys** stay at 9.

No protocol change: the key never travels.

An app older than this feature refuses the link as an invalid key.

## Tests

| # | Case | Expected |
|---|---|---|
| 1 | 18 symbols, mixed case, with dashes | Normalized; shown in six groups |
| 2 | Lengths 8, 10, 17 and 19 | `HB-KEY-INVALID`, reason length |
| 3 | Derivation vectors for 18 symbols | Go and the engine match |
| 4 | The 9-symbol vectors | Unchanged |
| 5 | A link with 18 symbols | Parsed in Go, the app and the site's key page |
| 6 | `key --rotate` on a strong key | 18 symbols again |
| 7 | Key entry in the app | Accepts both lengths |
