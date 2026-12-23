# Design: scoped keys

Status: APPROVED by the owner 2026-12-23, for the first release. Decision: [D44](../decisions.md). Tasks: HoleBridge-9sw.

**What it is.** An extra key that opens only the services you name. Give a friend a key for `minecraft`,
and they see `minecraft` and nothing else. The main key keeps opening everything.

## On the host

```sh
$ holebridge key add friends --services minecraft
Key "friends" opens: minecraft
Key: 3F8-Q2W-K7D
     (QR code)               Scan with a phone, or open:
                             https://holebridge.app/k#3F8Q2WK7D.<this key's own application key>
$ holebridge key ls
main      every service
friends   minecraft
$ holebridge key show friends    # the key, QR code and link again
$ holebridge key rm friends      # stops at once: its sessions close
```

- **Names** follow the rule for service names. `main` is reserved for the host key.
- **At most 16** scoped keys per host.
- `--services` takes names that exist. An unknown name fails and nothing is written.
- `holebridge service rm minecraft` also takes `minecraft` out of every scoped key, and says so. Otherwise a
  later service with the same name would be opened to the friend without anyone deciding it.
- A running host applies `add` and `rm` at once, through the control socket, as `service add` does.
- `holebridge status` shows the key name on each session row.

## host.json

```json
"keys": {
  "friends": { "key": "3F8-Q2W-K7D", "appKey": "<64 hex digits>", "services": ["minecraft"] }
}
```

A host older than this feature refuses the file, because it does not know `keys`. That is wanted: it must
not run without the limits the file asks for.

## Each scoped key has its own application key

The QR code of a key carries an application key. If a scoped key carried the deployment's, a friend would
hold half of the main key for good: removing their key would not take it back, and the only cure would be
`app-key --rotate`, which cuts off all your own devices.

So `key add` draws a new random application key for that key alone:

- a friend cannot test guesses of your main key, now or later;
- `key rm` ends their access completely, and nothing else has to change;
- a friend's second device needs the QR code or link too, or the TV handoff. The 9 symbols alone are
  not enough, as for any device that has never met the deployment.

The derivation does not change: it already takes the application key as an input.

## How the host serves several keys

- **Direct route:** one DHT server per key on the same DHT node, each with its own firewall and its own
  `sessionsPerKey` count. The other limits are shared by the whole host.
- **LAN route:** the same two ports. A probe is checked against each key's probe key, and the first Noise
  message is tried against each host key, main key first.
- **Services:** a session carries its key's scope. The handshake list, message 8, `open` and `flow` all read
  through it. A service outside the scope is answered as unknown (code 1), the same as one that does not
  exist, so a scoped key cannot find out what else you host.
- **Starting:** the main key is derived and served first, then the scoped keys one by one, because each
  derivation takes 64 MiB and up to a second on a small board.

## Protocol and app

No change. To the app, a scoped key is one more host, with its own name, services and application key.

## What a scoped key holder can still do

They learn the host's LAN addresses. They can run an impostor under *their* key, never under yours. They
can use the services you gave them without limit, so keep a login on anything sensitive.

## Turned down

- **Sharing the deployment's application key:** see above.
- **Read-only or time-of-day rules:** HoleBridge forwards bytes and cannot tell reading from writing.

## Tests

| # | Case | Expected |
|---|---|---|
| 1 | Handshake under a scoped key | Lists only its services |
| 2 | `open` and `flow` outside the scope | `open` is refused as unknown, `flow` gets no answer |
| 3 | The main key | Sees every service |
| 4 | `key rm` on a running host | Its server stops, its sessions close, the main key's stay |
| 5 | LAN probe and session under each key | Both answered, each with its own scope |
| 6 | `service rm` of a service a key covers | Gone from the key as well |
| 7 | A scoped link's application key | Differs from `app.key` |
