# S3 Object Storage Docker

Single-node, S3-compatible object storage driven by `make`. Pick **Silo** or
**RustFS** per server. Each app gets its own bucket and key. Public HTTPS goes
through [Caddy](https://github.com/sc0rp10n-py/caddy).

| Engine | Image | License | Notes |
| --- | --- | --- | --- |
| [Silo](https://github.com/pgsty/minio) | `pgsty/silo` | AGPLv3 | Community fork of MinIO, admin console restored. Same data format, env vars and `mc` client |
| [RustFS](https://rustfs.com) | `rustfs/rustfs` | Apache-2.0 | S3-compatible store written in Rust, with its own console and `rc` client |

> **Why not MinIO?** Upstream MinIO's community edition is archived (2026).
> `minio/minio` images were pulled from Docker Hub, and security fixes are
> no longer released. Silo continues the same codebase, so existing MinIO data
> and apps move over unchanged.

## Quick Start

Needs Docker Compose v2, `make`, `bash` and `openssl`.

```bash
make init             # .env with a random root password + data dirs
make up               # start Silo (ENGINE in .env)
make app NAME=myapp   # bucket "myapp" + its own key, prints the env vars
```

Prefer RustFS? `make init ENGINE=rustfs` on a fresh checkout, or set
`ENGINE=rustfs` in `.env`. Any command also takes `ENGINE=` inline.

## Make Targets

Run `make` for the full list.

| Target | What it does |
| --- | --- |
| `make init` | Create `.env` (random password) and `data/` dirs |
| `make up` / `make down` | Start (also applies `.env` changes) / stop (data is kept) |
| `make restart` / `make update` | Restart / pull latest image and recreate |
| `make ps` / `make logs` | Status / follow logs |
| `make cli` | Shell with `mc` (Silo) or `rc` (RustFS), alias `local` logged in as root |
| `make info` / `make buckets` | Server info / list buckets |
| `make app NAME=...` | Create bucket + key for one app. `RESET=1` issues a new secret |
| `make rm-app NAME=...` | Remove an app's key and policy. The bucket is kept |
| `make apps` | List app keys |
| `make site` / `make rm-site` | Public HTTPS through `../caddy` |
| `make backup` / `make restore FILE=...` | Archive / restore `data/<engine>` |

## Apps

```bash
make app NAME=myapp
```

```env
S3_ENDPOINT=http://127.0.0.1:9000
S3_REGION=us-east-1
S3_BUCKET=myapp
S3_ACCESS_KEY_ID=myapp
S3_SECRET_ACCESS_KEY=...
S3_FORCE_PATH_STYLE=true
```

The secret is shown once and not stored in this repo. The key has full
access to its own bucket and nothing else. Lost it? `make app NAME=myapp
RESET=1` issues a new one, and the old one stops working at once.

| App runs | Endpoint |
| --- | --- |
| On the host | `http://127.0.0.1:9000` |
| In a container | `http://172.17.0.1:9000` (Linux) |
| Elsewhere, or browsers (presigned URLs) | `https://$S3_DOMAIN` |

Use path-style requests (`forcePathStyle: true` in the AWS SDK).

Call it from a project's Makefile once, when setting up a server:

```make
S3_DIR ?= ../minio

s3:
	$(MAKE) -C $(S3_DIR) app NAME=myapp
```

## Public Access (Caddy)

Point DNS at the server, then in `.env`:

```env
S3_DOMAIN=s3.example.com
CONSOLE_DOMAIN=console.example.com   # optional
```

```bash
make up      # applies the public URLs to the engine
make site    # renders the Caddy site and installs it in ../caddy
```

`make site` uses Caddy's `make site`, so the config is validated before it
goes live. Uploads are streamed, and the Host header is kept, so request
signatures stay valid. Set `CADDY_DIR` if Caddy lives elsewhere and
`SITE_NAME` (default `s3`) if a server runs more than one instance.

The console is a root login page on the internet. Leave `CONSOLE_DOMAIN`
unset to keep it private and reach it with an SSH tunnel instead:

```bash
ssh -L 9001:127.0.0.1:9001 user@server   # then open http://localhost:9001
```

## Configuration

`.env`:

| Variable | Default | Purpose |
| --- | --- | --- |
| `ENGINE` | `silo` | `silo` or `rustfs` |
| `S3_ROOT_USER` / `S3_ROOT_PASSWORD` | `admin` / (required) | Root credentials, for you and the console only. Keep the password hex (URL-safe) |
| `BIND_ADDR` | `127.0.0.1` | Host interface for the published ports |
| `API_PORT` / `CONSOLE_PORT` | `9000` / `9001` | Host ports |
| `COMPOSE_FILE` | with `compose.bridge.yml` | Also publish the API on the Docker bridge. Commented out on macOS by `make init` |
| `BRIDGE_ADDR` | `172.17.0.1` | Bridge address, if `docker0` uses another subnet |
| `S3_DOMAIN` / `CONSOLE_DOMAIN` | unset | Public domains for `make site` |
| `CADDY_DIR` / `SITE_NAME` | `../caddy` / `s3` | Where Caddy lives / its site name |
| `SILO_IMAGE` / `RUSTFS_IMAGE` | `:latest` | Pin a release on servers |

The root password in `.env` is applied at every start, so changing it there
and running `make up` rotates it. App keys are not affected.

> **Security:** ports are published on `127.0.0.1` (and the Docker bridge)
> only. Docker-published ports bypass `ufw`/`iptables`, so
> `BIND_ADDR=0.0.0.0` exposes the server to the internet. Go through Caddy
> instead.

### Without make

```bash
docker compose --profile silo up -d --wait     # or --profile rustfs
docker compose --profile silo --profile rustfs down
```

On RustFS, the data dir must be owned by uid 10001 first (`make up` does
this for you).

## Data Layout

```text
data/silo/      # Silo objects, buckets, users, keys
data/rustfs/    # RustFS objects, buckets, users, keys
backups/        # make backup output
```

The engines keep separate data. Their on-disk formats differ, so switching
engines starts empty. To move objects across, run both on different ports
and use `mc mirror`.

## Backup & Restore

```bash
make backup                 # backups/silo-2026-01-01-120000.tar.gz
make backup STOP=1          # stops the engine during the copy (consistent)
make restore FILE=backups/silo-2026-01-01-120000.tar.gz
```

A backup is the whole data dir: objects, buckets, policies, users and keys.
Without `STOP=1`, objects written during the backup may be missing or
partial. `restore` checks the archive matches the engine, moves the current
data to `data/<engine>.pre-restore-<timestamp>`, extracts, and starts again.
Archives contain every key, so keep them private.

## License

[MIT](LICENSE)
