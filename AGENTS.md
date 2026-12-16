# AGENTS.md — Hermes Agent container

Runbook for this repo. Auto-injected into Hermes' context when it works here.

The deployed image tag lives in `docker-compose.yml`; resource limits and ports
live there and in the SSH configuration. Read them there.

**Do not append status updates, timestamps, or changelog entries to this
file.** It describes current state, not history. History belongs in git.

## What this is

NousResearch Hermes Agent in Docker, replacing the retired ZeroClaw Telegram
bot. Same bot, fresh brain. Persona: Crab 🦀 (`~/.hermes/SOUL.md`).

Data lives on the host in `~/.hermes`, bind-mounted to `/opt/data`, so the
image can be replaced without touching state.

```
host
├─ docker "hermes"        upstream stable image with SSH added
│   ├─ s6 → gateway       Telegram long-polling
│   ├─ s6 → dashboard     tailnet, login form + session cookie
│   └─     api_server     loopback, bearer key
├─ /home/yes/.hermes ─bind─▶ /opt/data
├─ 9router  (DO NOT TOUCH)
├─ MCP: parallel.ai + Composio
└─ ~/hermes-container     this repo
```

Host networking: reaches host loopback services (9router, redis, mysql), binds
host ports directly. The host Docker socket is mounted, giving Hermes full
control of the host Docker daemon and effectively root access to the host.
Docker-created containers are siblings and do not inherit Hermes' RAM cap.
No `~/.ssh`, no `~/.zeroclaw`, no
shared skill collection.

The image detects the socket's group at boot and adds the `hermes` user to it.
Docker bind-mount source paths refer to the host filesystem. Docker Compose uses the host's
read-only CLI plugin and musl loader; `docker compose` runs inside Hermes.

## Commands

```sh
cd ~/hermes-container

docker compose ps                     # status
docker compose logs -f                # follow
docker compose restart                # restart agent
docker compose down                   # stop (frees the Telegram token)
docker compose up -d                  # start

docker exec hermes hermes status      # gateway + platforms
docker exec hermes hermes -z "ping"   # one-shot turn
hermes                                # host wrapper for CLI/TUI
hermes tui                            # TUI (needs a TTY)
```

`hermes update` is not supported in Docker — build and deploy a new image
(see *Updating the image*).

### Remote shell

From another device on the tailnet, using a key authorized on the host:

```sh
ssh -p 2222 hermes@node0
```

Use `hermes@100.85.59.117` if the hostname does not resolve. SSH runs inside
the container, listens on the Tailscale address only, and supports SFTP.
Host keys persist in `~/.hermes/ssh-host-keys/`; the host's authorized keys
are mounted read-only. Password and root SSH login are disabled.

### Config

`~/.hermes/config.yaml` is the source of truth. Edit via the in-container CLI
so upstream comments survive:

```sh
docker exec hermes hermes config get model
docker exec hermes hermes config set model.default lite
```

Quirks: `config set` rejects single-argument `key=value`; `{env:FOO}` parses
as a YAML dict (use `${env:FOO}`); `stt.provider` emits a false "not a
recognized config key" notice but is real.

### Models

Default model is Nous Portal — **do not edit the `model:` block**.

`providers.ninerouter` points at 9router and carries a `models:` allowlist.
That list is what surfaces Gemini 3.8 in the `/model` picker. Add models
there, not in 9router. `providers:` entries match by **base_url**, not name.

`-m` alone does not switch provider — it fails "isn't available on Nous
Portal". Pass both:

```sh
docker exec hermes hermes -z "ping" -m ag/gemini-3.8-flash-medium --provider ninerouter
```

Also live: `stt.provider: groq`, `approvals.mode: off` (yolo), `mcp_servers`
limited to `parallel` + `composio`.

### 9router — do not modify

Leave it alone and keep it serving. Don't add or change models inside it.
Friendly names are *combos*; provider models are slash-prefixed; antigravity
uses the `ag/` prefix.

### Surfaces

| Surface | Address | Auth |
|---|---|---|
| Telegram | existing bot, inherited from ZeroClaw | user-id allowlist |
| Dashboard | tailnet, dashboard port | username/password (generated) |
| Local API | loopback, API port | `Authorization: Bearer <API_SERVER_KEY>` |

Dashboard uses the bundled `dashboard_auth/basic` plugin: a **login form**,
not HTTP Basic, issuing a signed session cookie. Neither HTTP surface is
public. Credentials: `~/.hermes/dashboard-credentials.txt`.

### Paths

| What | Where |
|---|---|
| Compose | `~/hermes-container/docker-compose.yml` |
| Compose secrets (gitignored) | `~/hermes-container/.env` |
| Runtime secrets | `~/.hermes/.env` |
| Config | `~/.hermes/config.yaml` |
| Dashboard + API credentials | `~/.hermes/dashboard-credentials.txt` |
| Persona | `~/.hermes/SOUL.md`, `~/.hermes/memories/USER.md` |
| Sessions / state | `~/.hermes/state.db` (SQLite, WAL) |
| Dependency generations | `~/.hermes/installs/` (PM-managed venv) |
| Skills | `~/.hermes/skills/` |
| Logs | `~/.hermes/logs/`, `docker compose logs` |
| Install plan | `~/.opencode/plan/install-hermes-agent.md` |

### Secrets

Four day-one credentials, reused from ZeroClaw, nothing rotated. Decrypted
from `~/.zeroclaw/config.toml` via `decrypt_secret()` in
`~/bin/zeroclaw-telegram-watchdog.py`:

| Secret | Origin |
|---|---|
| `TELEGRAM_BOT_TOKEN` | `[channels.telegram.main].bot_token` |
| `GROQ_API_KEY` | `[providers.transcription.groq.default].api_key` |
| `NINEROUTER_API_KEY` | `[providers.models.custom.9router].api_key` |
| `COMPOSIO_API_KEY` | `[composio].api_key` |

### Resource limits

Capped in compose so a runaway turn can't eat the host: hard RAM cap, soft
reservation, swap allowance on top. The swap allowance stops a memory spike
becoming an OOM kill — s6 would restart the gateway and drop the in-flight
Telegram turn.

```sh
docker inspect hermes --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}'
docker stats --no-stream hermes
```

Limit changes need `docker compose up -d`; `restart` doesn't reapply cgroup
settings.

## Cloudflare Tunnel

The agent can fully drive the host's tunnel. Host networking reaches metrics
and public hostnames; bind mounts supply binary, config, origin cert, live
log. `TUNNEL_ORIGIN_CERT` points the CLI at the mounted cert, so `cloudflared
tunnel info` and `tunnel route dns` need no extra flags.

```sh
docker exec hermes cloudflared-ctl status    # tunnel process status
docker exec hermes cloudflared-ctl ready     # registered with the edge?
docker exec hermes cloudflared-ctl restart   # restart the host's tunnel
docker exec hermes cloudflared-ctl log       # tail the host log
docker exec hermes cloudflared-ctl metrics   # live metrics
docker exec hermes cloudflared-ctl info      # tunnel info via the API
docker exec hermes cloudflared-ctl config    # effective ingress config
```

**The bridge.** The container has its own PID namespace, so it can't signal
the host's `cloudflared`. `--pid=host` would fix that but breaks s6-overlay
(entrypoint stops being PID 1) and takes the dashboard down. So
`~/bin/cloudflared-bridge.sh` runs host-side and watches a request directory;
the container writes a request, reads the reply. A supervised watcher picks
requests up within about a second. Requests carry a sequence number so a slow
reply to an older action can't be read as the answer to a newer one. The
bridge grants no host access beyond the tunnel itself.

**Caveat:** a mistaken `cloudflared-ctl restart` drops every public hostname
for a few seconds. Cron supervision recovers it either way.

## Updating the image

Nothing is compiled on this host. GitHub Actions builds the image and pushes it
to GHCR; the host pulls and runs it. Runs daily at 03:17 UTC on its own, so the
manual dispatch below is only for building now or pinning a commit.

```sh
cd ~/hermes-container
gh workflow run build-image.yml                     # current upstream main
gh workflow run build-image.yml -f sha=<40-char>    # one specific commit
gh run watch "$(gh run list --workflow=build-image.yml -L1 \
    --json databaseId -q '.[0].databaseId')" --exit-status
```

Cold ~14 min, warm ~6 min; the run summary prints the finished tag. Compose
follows `:latest`, which only moves to main's head, so a deploy is:

```sh
docker compose pull
docker compose up -d
```

`pull` is what fetches the new image; `up -d` alone reuses the local one.
Compose names the image directly and has no `build:` section, so nothing is
ever compiled here.

`build-image.yml` builds two layers — upstream source at the pinned commit, then
this repo's Dockerfile plus `sshd/` — smoke-tests that the gateway answers on
9119 and 8642, and pushes `hermes-agent-ssh:<commit>`. `:latest` follows main's
head only. The container is replaced and the bot is briefly offline; data stays
in `~/.hermes`. Hermes migrates configuration on startup and saves timestamped
config and environment backups. There is no rehearsal, automatic health check or
automatic rollback — use the README's cutover and rollback procedure.
`scripts/build-upstream.sh` builds and verifies the same image locally when GHCR
is unreachable. Remove old images individually with `docker image rm`; never use
`docker system prune`.

GitHub disables a scheduled workflow after 60 days without repository activity
and emails a warning; any push to `master` re-enables it. If `:latest` stops
moving for no reason, check that before debugging the build.

## Updating the desktop client

The Electron **light** client on the desktop host is built here too, by
`build-light.yml`, and published as one prerelease per commit tagged
`light-<sha7>`. It runs daily at 04:43 UTC; a run whose commit is already
published skips the build and succeeds, so a green run means "already current"
and only a newly published commit triggers a build.

```sh
gh workflow run build-light.yml -f sha=<40-char>   # only to build a commit by hand
```

Upstream ships no light artifact (every release lane hardcodes
`--variant bundled`), so these are unofficial builds of MIT-licensed source: not
NousResearch releases, no upstream signature. The job builds with upstream's own
`scripts/build-bundle.sh --variant light`, extracts the AppImage to verify
`Hermes Light <sha7>` / `com.nousresearch.hermes-light-<sha7>`, and attaches the
sha256.

On the desktop host, `hermes-light-install` with no argument takes the newest
published release and does the whole update: download, digest and identity
checks, payload swap with the old build kept as
`~/.local/opt/hermes-light-8d035413.backup-<old>-before-<new>`, user data carried
over, launcher rewritten, backups rotated, app started and checked for its
window class. It exits with "nothing to do" when that release is already the
installed commit (`--refresh` reinstalls it); a named `<sha7>` pins a commit.
`hermes-light-build` is the offline fallback and builds from a local checkout;
`--rotate-only` prunes rollback copies without building.

## Rules

1. **Don't edit the `model:` block.** The Nous Portal default is deliberate.
2. **Don't touch 9router.** Add models to Hermes' `providers.ninerouter.models`.
3. **Never `docker system prune`.** Remove unneeded images individually.
4. **Never two gateways on one data volume.**
5. **Never `docker exec hermes hermes …` without `-u 1000`** for writes —
   root-owned files break the gateway on next boot.
6. **Leave `~/.zeroclaw` intact** — it still decrypts all four credentials.
7. **Don't log into this file.** No status updates, timestamps, or changelog
   entries — those go in git history.

## Known residuals

1. **No `gh`, `jq` or `sqlite3` CLI in the image.** Use
   `python -c "import sqlite3"`; GitHub tooling needs a derived image.
2. **Yolo plus host networking.** The agent reaches host redis (no auth),
   mysql, and the 9router dashboard over loopback. Accepted deliberately; one
   `approvals.deny` line reverses it.
3. **ZeroClaw skill collection not mounted.** Hermes ships its own bundled
   skills; the shared collection is wired up separately.
4. **ZeroClaw's secrets stay reusable** — `.secret_key` and `config.toml` still
   decrypt all four credentials.
5. **Cold boot discards the Telegram backlog** (Hermes default). Messages sent
   while the container was down are dropped, not replayed.
6. **Image is large, host disk finite.** Never `docker system prune`.
7. **The agent can restart the host's tunnel** — by design, but a mistaken
   restart drops every public hostname for a few seconds.
8. **`hermes doctor` reports npm advisories** in the web and TUI workspaces.
   Needs an upstream lockfile fix, then a rebuilt image.

## Stopping the container

```sh
cd ~/hermes-container && docker compose down
```

The Telegram token is released the moment the container stops, so the bot can
move to another runtime. Nothing else changes: ZeroClaw stays stopped,
`~/.zeroclaw` stays intact, 9router untouched.
