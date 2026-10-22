# Hermes Agent (container)

Replacement for the retired ZeroClaw Telegram bot. Runs the upstream
[NousResearch Hermes Agent](https://github.com/NousResearch/hermes-agent) image
(`nousresearch/hermes-agent:stable`, v0.22.3) with a single, tailored compose file.

Same Telegram bot, fresh brain: `trai1234323323_ZeroClaw_bot` still talks to
trai, but the agent's memory, skills and sessions start empty.

---

## Architecture

```
host (Alpine 3.24, OpenRC, Tailscale 100.85.59.117)
│
├─ docker container "hermes"     nousresearch/hermes-agent:stable
│   ├─ s6 → gateway service      Telegram long-polling, bot id 8915783796
│   ├─ s6 → dashboard service    100.85.59.117:9119  (username/password login)
│   └─     api_server            127.0.0.1:8642       (bearer key)
│
├─ /home/yes/.hermes  ──bind──▶  /opt/data
│     config.yaml  .env  state.db  skills/  memories/  sessions/  logs/
│
├─ 9router (untouched)           http://100.85.59.117:20128/v1   model: cmdc
├─ MCP: parallel.ai  +  Composio
└─ ~/hermes-container             this repo (compose + runbook, no remote)
```

Only one mount: `~/.hermes:/opt/data`. No docker socket, no `~/.ssh`, no
`~/.zeroclaw`, no shared skill collection.

Host networking (`network_mode: host`) means the container binds host ports
directly and can reach the host's loopback services (9router, redis, mysql).

---

## Day-to-day

```sh
cd ~/hermes-container

docker compose up -d          # start
docker compose ps             # status
docker compose logs -f        # follow logs
docker compose restart        # restart the agent
docker compose down           # stop (frees the Telegram token)
docker compose pull && docker compose up -d    # image update
```

`hermes update` is not supported in Docker — pull a new image instead.

### CLI / TUI

The CLI and the Telegram gateway are the same binary and the same
`~/.hermes/config.yaml` + `state.db`. A host wrapper is installed at
`~/bin/hermes`:

```sh
hermes status                 # gateway + platform status
hermes -z "what's up"         # one-shot turn
hermes tui                    # TUI (allocates a TTY)
hermes --help                 # full CLI
```

### Where things live

| What | Where |
|---|---|
| Compose file | `~/hermes-container/docker-compose.yml` |
| Compose secrets (gitignored) | `~/hermes-container/.env` |
| Runtime secrets (mode 600) | `~/.hermes/.env` |
| Config | `~/.hermes/config.yaml` |
| Dashboard + API credentials | `~/.hermes/dashboard-credentials.txt` (mode 600) |
| Persona | `~/.hermes/SOUL.md`, `~/.hermes/memories/USER.md` |
| Sessions / state | `~/.hermes/state.db` (SQLite, WAL) |
| Logs | `~/.hermes/logs/` and `docker compose logs` |
| 58 bundled skills | `~/.hermes/skills/` (12 category dirs) |

---

## Surfaces

| Surface | Address | Auth |
|---|---|---|
| Telegram | bot `trai1234323323_ZeroClaw_bot` | allowlist: user id `7208961162` |
| Dashboard | http://100.85.59.117:9119 | username/password (generated) |
| Local API | http://127.0.0.1:8642/v1 | `Authorization: Bearer <API_SERVER_KEY>` |

The dashboard uses Hermes' bundled basic-auth provider: it renders a **login
form** (not HTTP Basic) and hands out a signed session cookie. Credentials are
in `~/.hermes/dashboard-credentials.txt`.

The local API is bound to loopback only. The dashboard is bound to the tailnet
IP only — never reachable from the public internet. Both are unreachable
without credentials.

---

## Configuration

Model and provider (in `~/.hermes/config.yaml`):

```yaml
model:
  default: cmdc
  provider: custom
  base_url: http://100.85.59.117:20128/v1
  key_env: NINEROUTER_API_KEY
  api_mode: chat_completions

providers:
  ninerouter:
    api: http://100.85.59.117:20128/v1
    key_env: NINEROUTER_API_KEY
    api_mode: chat_completions
    default_model: cmdc
    context_length: 1000000
```

Edit with the in-container CLI so comments survive:

```sh
docker exec hermes hermes config set model.default lite
docker exec hermes hermes config get model
```

9router exposes `cmdc` (1M ctx), `auto`, `high`, `light`, `lite`, `toan` and a
few hundred upstream models. Switch from Telegram with `/model`.

Other settings:

- `stt.provider: groq` — voice messages transcribed with `whisper-large-v3-turbo`
- `approvals.mode: off` — yolo; the agent runs commands without asking
- `mcp_servers.parallel` — web search / fetch (no key needed)
- `mcp_servers.composio` — Composio tools (key header from `$COMPOSIO_API_KEY`)

### Secrets

All four day-one credentials are **reused from the retired ZeroClaw store** —
nothing was rotated. They were decrypted from `~/.zeroclaw/config.toml` with the
`decrypt_secret()` routine in `~/bin/zeroclaw-telegram-watchdog.py` and written
to `~/.hermes/.env` (mode 600) plus `~/hermes-container/.env` (gitignored).

| Secret | Origin |
|---|---|
| `TELEGRAM_BOT_TOKEN` | `config.toml` → `[channels.telegram.main].bot_token` |
| `GROQ_API_KEY` | `config.toml` → `[providers.transcription.groq.default].api_key` |
| `NINEROUTER_API_KEY` | `config.toml` → `[providers.models.custom.9router].api_key` |
| `COMPOSIO_API_KEY` | `config.toml` → `[composio].api_key` |

Regenerate them with the same script that was used at install time (see the
git history / the plan in `~/.opencode/plan/install-hermes-agent.md`).

---

## Resource limits

The container is capped so a runaway turn can never eat the host:

```yaml
mem_limit: 2560m       # hard cap: 2.5 GB RAM
mem_reservation: 768m  # soft limit: host may reclaim under pressure
memswap_limit: 3840m   # RAM + swap combined = 2.5 GB RAM + 1.25 GB swap
```

Inside the cgroup that resolves to `memory.max=2684354560` and
`memory.swap.max=1342177280` — the 1.25 GB swap allowance is what keeps a
memory spike from turning into an OOM kill. An OOM kill would be auto-restarted
by s6, but it would drop the in-flight Telegram turn.

Idle usage is ~660 MB (gateway ~417 MB + dashboard ~240 MB), so the cap leaves
roughly 3.8x headroom for a busy 1M-context session on a 7.8 GB host.

Check the live values:

```sh
docker inspect hermes --format '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.MemoryReservation}}'
docker exec hermes cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.swap.max
docker stats --no-stream hermes
```

Change the limits in `docker-compose.yml` and re-create the container
(`docker compose up -d`) — a `restart` does not pick up new cgroup settings.

---

## Cloudflare Tunnel access

The agent can fully drive the host's Cloudflare tunnel. The container shares
the host's network namespace (`network_mode: host`), so it reaches the
tunnel's metrics and public hostnames directly; bind mounts supply the rest.

| What | Where in the container |
|---|---|
| Host's `cloudflared` binary (static ELF) | `/usr/local/bin/cloudflared` |
| Tunnel config, origin cert, credentials | `/home/yes/.cloudflared/` (writable) |
| Live log, pidfile, bridge handshake dir | `/home/yes/.local/state/cloudflared/` |
| Control wrapper | `/usr/local/bin/cloudflared-ctl` |

```sh
docker exec hermes cloudflared-ctl status      # tunnel process status
docker exec hermes cloudflared-ctl ready       # registered with the edge?
docker exec hermes cloudflared-ctl restart     # restart the host's tunnel
docker exec hermes cloudflared-ctl log         # tail the host's log
docker exec hermes cloudflared-ctl metrics     # live cloudflared metrics
docker exec hermes cloudflared-ctl info        # tunnel info via the API
docker exec hermes cloudflared-ctl config      # effective ingress config
```

`TUNNEL_ORIGIN_CERT` points the CLI at the mounted cert, so `cloudflared
tunnel info` and `tunnel route dns` work with no extra flags.

**The bridge.** The container has its own PID namespace, so it cannot signal
the host's `cloudflared` process. `--pid=host` would fix that but breaks
s6-overlay (the entrypoint stops being PID 1) and takes the dashboard down
with it. Instead, `~/bin/cloudflared-bridge.sh` runs on the host and watches
`~/.local/state/cloudflared/ctl/` for requests; the container writes one and
reads the reply. A supervised watcher (`bridge start`, kept alive by cron)
picks requests up within ~1s. Requests carry a sequence number so a slow
reply for an older action can never be read as the answer to a newer one.

The bridge is **host-side only** — it acts on the host's real process. It
does not grant the container any new host access beyond the tunnel itself.

---

## 2am checklist

```sh
cd ~/hermes-container
docker compose ps                     # Up, restarts=0
docker compose logs --tail=100        # no tracebacks, no 409 conflicts
docker exec hermes hermes status      # gateway running, platforms connected
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $(grep API_SERVER_KEY ~/.hermes/.env | cut -d= -f2)" \
  http://127.0.0.1:8642/v1/models     # 200
```

---

## Updating

```sh
cd ~/hermes-container
./update.sh check              # current vs available, no changes
./update.sh rehearsal v0.22.4  # dry-run the new image against a COPY of the data
./update.sh apply v0.22.4      # backup -> pull -> recreate -> verify
./update.sh verify             # run the health checks on their own
./update.sh rollback <digest>  # return to a previous image
```

`update.sh apply` pins `docker-compose.yml` to an exact image digest, so the
running container can never drift to a newer build on its own. `stable` is a
floating tag; without the pin, `docker compose pull` would silently move it.

**Always rehearse first.** `apply` touches the live `~/.hermes`. The rehearsal
runs the candidate image against a copy, so the live volume is only ever
touched by an image you have already seen boot cleanly.

### Failure cases

| # | Case | Symptom | Handling |
|---|---|---|---|
| 1 | **Malformed `config.yaml`** | Hermes does **not** crash — it falls back to built-in defaults with a warning. Gateway "runs", model shows `(not set)`, Telegram platform vanishes, all saved settings ignored. | `update.sh verify` runs `hermes config check` (exit 1 on malformed) and checks for `Model: (not set)`. A corrupt copy is saved to `~/.hermes/backups/config/config.yaml.corrupt.*`. |
| 2 | **Config schema migration** | The new image bumps `_config_version` and stage2 rewrites `config.yaml` in place. | Automatic: `docker_config_migrate.py` snapshots to `~/.hermes/backups/config/` first and restores it if the migration fails. Rehearsal shows the before/after hash and diff. |
| 3 | **Migration below the support floor** | A config older than schema v12 cannot be auto-migrated; the boot warns and continues on the old file. | Never applies here (config is v51, floor is v12). |
| 4 | **Two gateways on one data volume** | Concurrent gateways corrupt `state.db` (19 MB, 43 tables) and the two fight over the Telegram long-poll. | `update.sh` preflight refuses to apply if any other Hermes container is running. |
| 5 | **Telegram 409 / dropped backlog** | A second poller on the same bot token causes 409 conflicts; the losing side retries 5x (15–55 s) then dies. | Same preflight guard. |
| 6 | **Dependency generation mismatch** | `~/.hermes/installs/` holds a PM generation (6.3 GB) with its own venv. If it is lost, plugins lose their deps (`ModuleNotFoundError: supermemory`) and MCP servers break. | `installs/` is part of the bind mount, so it survives. The rehearsal hardlinks it and fails loudly on `ModuleNotFoundError`. |
| 7 | **Bundled skills churn** | A new image ships different bundled skills; stage2 re-syncs them over the local copies. | `skills_sync.py` is hash-aware: it only overwrites a local skill when it still matches the origin hash, so customised skills are preserved. |
| 8 | **Disk exhaustion** | Each image is 4.57 GB; the old one must be kept for rollback. | Preflight requires 12 GB free. Never `docker system prune` — delete images individually. |
| 9 | **Rollback after a bad migration** | Going back to the old image is not enough if the new image already rewrote `config.yaml`. | `update.sh rollback` restores the image; the config backup (`~/backups/hermes-updates/critical-<stamp>.tgz`) is restored on top if needed. |
| 10 | **Port collision** | Dashboard 9119 and API 8642 are on the host network; a stale container still holding them blocks the new one. | `apply` recreates with `--force-recreate` (stop-then-start), and verify checks both return 200. |

### Backups

| What | Where | Size |
|---|---|---|
| Quick state snapshot | `~/.hermes/state-snapshots/<stamp>-<label>/` | 19 MB, ~4 s |
| Critical files | `~/backups/hermes-updates/critical-<stamp>.tgz` | 57 KB |
| Pre-update state record | `~/backups/hermes-updates/state-<stamp>.txt` | 275 B |
| Full archive | `hermes backup -o <path>.zip` | 236 MB, ~54 s |

`hermes backup --quick` is the one to run before anything risky — it captures
config, `state.db`, `.env`, auth and cron in about four seconds.

---

## Rollback

```sh
cd ~/hermes-container && docker compose down
```

That is all it takes. The Telegram token is released the moment the container
stops, so the bot can be moved to another runtime. Nothing else on the host
changes: the ZeroClaw container stays `Exited`, `~/.zeroclaw` stays intact, and
9router is untouched.

Pre-install backup of `~/.hermes`:
`~/backups/hermes-preinstall-home-20261021-205508.tgz`.

---

## Known residuals

1. **No `gh`, `jq` or `sqlite3` CLI in the image.** Use `python -c "import
   sqlite3"` for DB work; GitHub tooling needs a derived image.
2. **Yolo + host networking.** The agent can reach the host's redis (no auth),
   mysql and the 9router dashboard over loopback. Accepted deliberately; one
   `approvals.deny` line reverses it if that changes.
3. **The ZeroClaw skill collection is not mounted.** Hermes ships 58 skills of
   its own; trai will wire up the shared collection separately.
4. **ZeroClaw's `enc2` secrets remain reusable forever** — `.secret_key` and
   `config.toml` still decrypt all four credentials.
5. **Cold boot discards the Telegram backlog** (`drop_pending_on_cold_boot:
   true`, the Hermes default). Messages sent while the container was down are
   dropped, not replayed.
6. **The image is 4.57 GB** and the host has ~66 GB free. Never run
   `docker system prune`.
7. **The agent can now restart the host's tunnel.** That is the point of the
   bridge, but it means a mistaken `cloudflared-ctl restart` takes down every
   public hostname (`*.mairapvipproforsure.id.vn`) for a few seconds. The
   tunnel is supervised by cron and comes back on its own either way.
