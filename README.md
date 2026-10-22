# hermes-container

Docker deployment of the NousResearch Hermes Agent, replacing the retired
ZeroClaw Telegram bot.

**Runbook: [AGENTS.md](AGENTS.md)**

`AGENTS.md` covers architecture, commands, model configuration, the tunnel
bridge, the image-update procedure and its failure modes, backups, rules and
residuals. Written for agent consumption; auto-injected into Hermes' context
when it works in this directory.

```sh
cd ~/hermes-container

docker compose ps                 # status
docker compose logs -f            # follow logs
docker exec hermes hermes status  # gateway + platforms

./update.sh check                 # current vs available image
./update.sh rehearsal <version>   # dry-run an update against a copy
./update.sh apply <version>       # backup -> pull -> recreate -> verify
./update.sh verify                # health checks
```

| File | Purpose |
|---|---|
| `AGENTS.md` | the runbook |
| `docker-compose.yml` | the deployment — authoritative digest and limits |
| `update.sh` | image update: rehearsal, backup, verify, rollback |
| `.env.example` | template for compose secrets (real `.env` gitignored) |
| `.gitignore` | keeps `.env` out of git |

Install record: `~/.opencode/plan/install-hermes-agent.md`.
