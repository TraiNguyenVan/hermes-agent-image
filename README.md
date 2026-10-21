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
