# HoleBridge with docker compose

Example compose files that run the HoleBridge host beside home-lab services. They use the host image from
[docs/cli.md, install](../../docs/cli.md#install) and need Linux: the host uses host networking, which
Docker Desktop for macOS and Windows does not provide in the same way (run the installed binary there).

| File | What it runs |
|---|---|
| [`generic/compose.yaml`](generic/compose.yaml) | The HoleBridge host on its own, for services already running on this machine or its network. |
| [`jellyfin/compose.yaml`](jellyfin/compose.yaml) | Jellyfin, published on `127.0.0.1:8096` only, and a HoleBridge host that shares it. |

The image path `ghcr.io/andrewloable/holebridge` is a placeholder until the project registers it
(decisions Q8). Pin the images to the versions you tested before you rely on them.

## Start

From the folder of the example:

```sh
docker compose up -d
```

The host starts with no services. Its config directory is the `holebridge` volume, mounted at `/config`;
it holds `host.json`, `app.key` and `identity.key`, so keep the volume across upgrades.

## Add services

Run the host's own commands inside its container. A running host picks up the change at once and pushes
it to the connected apps:

```sh
docker compose exec holebridge holebridge service add jellyfin 127.0.0.1:8096
docker compose exec holebridge holebridge service add web 127.0.0.1:8080
docker compose exec holebridge holebridge service add ssh 22 --kind tcp
docker compose exec holebridge holebridge service ls
```

The host runs on this machine's network, so a target is `127.0.0.1:<port>` for a container that publishes
that port here, or an address on your network. The commands and their options are in
[docs/cli.md, commands](../../docs/cli.md#commands).

## Pair an app

Show the host's key, QR code and link in your terminal:

```sh
docker compose exec holebridge holebridge key
```

Scan the QR code with your phone, or open the link on it. **The QR code and the link are secrets:** they
carry the deployment's application key, so share them only with people you trust
([docs/install.md, the application key](../../docs/install.md#the-application-key)).

Do not add `tty: true` to the holebridge service, and do not read the key with `docker compose logs`. The
banner prints the key block only when stdout is a terminal, so without a tty the logs hold the Hosting,
LAN and Internet lines and never the key.

## Upgrade

```sh
docker compose pull
docker compose up -d
```

The `holebridge` volume keeps the keys, so paired apps keep working.
