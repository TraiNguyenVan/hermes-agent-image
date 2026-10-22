# AGENTS.md — Hermes Agent container

Runbook for this repo. Auto-injected into Hermes' context when it works here.

Authoritative values (image digest, resource limits, ports) live in
`docker-compose.yml`. Read them there; don't copy them here.

**Do not append status updates, timestamps, or changelog entries to this
file.** It describes current state, not history. History belongs in git.

## What this is

NousResearch Hermes Agent in Docker, replacing the retired ZeroClaw Telegram
bot. Same bot, fresh brain. Persona: Crab 🦀 (`~/.hermes/SOUL.md`).

Data lives on the host in `~/.hermes`, bind-mounted to `/opt/data`, so the
image can be replaced without touching state.

```
host
├─ docker "hermes"        upstream image, digest-pinned in compose
│   ├─ s6 → gateway       Telegram long-polling
│   ├─ s6 → dashboard     tailnet, login form + session cookie
│   └─     api_server     loopback, bearer key
├─ /home/yes/.hermes ─bind─▶ /opt/data
├─ 9router  (DO NOT TOUCH)
├─ MCP: parallel.ai + Composio
└─ ~/hermes-container     this repo
```

Host networking: reaches host loopback services (9router, redis, mysql), binds
host ports directly. No docker socket, no `~/.ssh`, no `~/.zeroclaw`, no
shared skill collection.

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

`hermes update` is not supported in Docker — pull a new image.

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

```sh
cd ~/hermes-container
./update.sh check              # current vs available, no changes
./update.sh rehearsal <version>  # dry-run against a COPY of the data
./update.sh apply <version>      # backup -> pull -> recreate -> verify
./update.sh verify             # health checks alone
./update.sh rollback <digest>  # return to a previous image
```

`apply` pins compose to an exact digest so the container can't drift on its
own. `stable` is a floating tag; without the pin, `docker compose pull` moves
it silently.

**Always rehearse first.** `apply` touches live `~/.hermes`; the rehearsal
boots the candidate image against a copy, so live data only ever meets an
image already seen booting cleanly.

### Failure cases

| Case | Symptom | Handling |
|---|---|---|
| **Malformed `config.yaml`** | Hermes doesn't crash — falls back to built-in defaults with a warning. Gateway "runs", model unset, Telegram platform vanishes, settings ignored. | `verify` runs `hermes config check` (non-zero on malformed) and checks for an unset model. Corrupt copy kept in `~/.hermes/backups/config/`. |
| **Schema migration** | A new image may bump the schema version and rewrite `config.yaml` in place. | Automatic: the image snapshots to `~/.hermes/backups/config/`, restores on failure. Rehearsal prints the diff. |
| **Migration below support floor** | Very old configs can't auto-migrate; boot warns and continues on the old file. | Only for very old configs. |
| **Two gateways, one data volume** | Concurrent gateways corrupt the state database and fight over the Telegram long-poll. | Preflight refuses to apply while another Hermes container runs. |
| **Telegram conflict** | Second poller on the same token gets HTTP 409; loser retries, then dies. | Same preflight guard. |
| **Dependency generation mismatch** | The PM generation under `~/.hermes/installs/` holds plugin deps in its own venv. Lost → plugins lose deps, MCP servers break. | It's in the bind mount, so it survives. Rehearsal hardlinks it and fails loudly on a missing module. |
| **Bundled skills churn** | A new image re-syncs bundled skills over local copies. | Sync is hash-aware: overwrites only when the local copy still matches the origin hash. Customised and user-added skills survive. |
| **Disk exhaustion** | Each image is multi-GB; the previous one is kept for rollback. | Preflight checks free space. Never `docker system prune` — delete images individually. |
| **Rollback after bad migration** | Restoring the old image isn't enough if the new image already rewrote `config.yaml`. | `rollback` restores the image; restore the saved config on top if needed. |
| **Port collision** | Dashboard and API bind host-network ports; a stale container holding them blocks the new one. | `apply` recreates stop-then-start; verify checks both answer. |

### Backups

`hermes backup --quick` before anything risky: config, state, secrets, auth,
cron in seconds. A full archive is larger and slower but holds everything.

`update.sh apply` backs up on its own: quick state snapshot, tarball of the
critical files, and a record of the exact image and config that were running.

## Health check

```sh
cd ~/hermes-container && ./update.sh verify
```

Covers: binary runs, config parses, gateway up, Telegram attached, default
model responds, a Gemini 3.8 model responds, both HTTP surfaces answer, config
keeps its schema stamp, ninerouter allowlist intact, RAM cap enforced.

## Rules

1. **Don't edit the `model:` block.** The Nous Portal default is deliberate.
2. **Don't touch 9router.** Add models to Hermes' `providers.ninerouter.models`.
3. **Never `docker system prune`** — deletes the rollback image. Use
   `docker rmi` per image.
4. **Never two gateways on one data volume.**
5. **Never `docker exec hermes hermes …` without `-u 1000`** for writes —
   root-owned files break the gateway on next boot.
6. **Always rehearse before applying an image update.**
7. **Never `docker compose pull`** — it moves the floating tag. Use
   `./update.sh apply`.
8. **Leave `~/.zeroclaw` intact** — it still decrypts all four credentials.
9. **Don't log into this file.** No status updates, timestamps, or changelog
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

## Rollback

```sh
cd ~/hermes-container && docker compose down
```

The Telegram token is released the moment the container stops, so the bot can
move to another runtime. Nothing else changes: ZeroClaw stays stopped,
`~/.zeroclaw` stays intact, 9router untouched.
