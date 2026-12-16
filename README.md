# hermes-container

Docker deployment of the NousResearch Hermes Agent, replacing the retired
ZeroClaw Telegram bot.

**Runbook: [AGENTS.md](AGENTS.md)**

`AGENTS.md` covers architecture, commands, model configuration, the tunnel
bridge, the image-update procedure, backups, rules and
residuals. Written for agent consumption; auto-injected into Hermes' context
when it works in this directory.

```sh
cd ~/hermes-container

docker compose ps                 # status
docker compose logs -f            # follow logs
docker exec hermes hermes status  # gateway + platforms

docker compose build --pull       # rebuild with the current stable image
docker compose up -d              # replace the container
```

## Build an upstream commit

Building happens on GitHub Actions — `.github/workflows/build-image.yml` builds
both layers and pushes `hermes-agent-ssh:<sha>` to GHCR, so the host only pulls.
The script below stays as the offline path: it builds and verifies locally
without a runner or a registry.

Run from this repository on the Docker host. The build runs on the default
BuildKit builder, so the upstream image lands directly in the local image store
with no client-side export. It adds this repository's packages and SSH
configuration, then verifies the result in a disposable container.

```sh
./scripts/build-upstream.sh              # pin the current upstream main
./scripts/build-upstream.sh "$revision"  # use a full SHA already on main
```

The script prints the verified `hermes-agent-ssh:<sha>` tag and image ID.
Use the image's OCI revision label to identify the checkout. Reuse is keyed on
the revision *and* the build context (`Dockerfile`, `.dockerignore`, `sshd/`),
recorded in the `dev.hermes.context-sha256` label: editing either rebuilds the
candidate instead of reusing the old one, and because the base tag is unchanged
only the package layer's dependants re-run. Uncommitted edits are included, so
the script warns when the context is dirty.

Rerunning for the same revision and context repeats verification only. The
smoke test uses fresh state, bridge networking, and a disposable API key.
It checks the CLI, dashboard, gateway API, and SSH configuration. Telegram
and Zalo delivery are checked after cutover.

If the builder cache needs to be reclaimed, run `docker buildx prune` between
builds. That drops both layer history and the apt package cache, so the next
revision pays a source rebuild and one package download. Remove old candidate
images individually once they are no longer needed.

### Manual cutover

1. Set `revision` to the upstream commit CI built and verified, and
   `backup_parent` to a protected directory on a separate mounted
   filesystem. Check both paths with
   `df -h /home/yes/.hermes "$backup_parent"` and verify that the backup
   filesystem has enough free space for the full state directory. Verify
   the host also has space to restore a second copy of the state if needed.
2. Run the following in a shell with `set -e`. Save the printed backup
   directory and previous image. Stopping the gateway starts the maintenance
   window. If the backup fails, bring the old gateway back with
   `docker compose up -d gateway` before retrying.

   ```sh
   set -e
   candidate="ghcr.io/trainguyenvan/hermes-agent-ssh:$revision"
   docker pull "$candidate"
   test "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$candidate")" = "$revision"
   previous_image=$(docker inspect -f '{{.Config.Image}}' hermes)
   backup_dir=$(mktemp -d "$backup_parent/hermes-XXXXXXXX")
   printf 'Backup directory %s\nPrevious image %s\n' "$backup_dir" "$previous_image"

   docker compose stop gateway
   sudo tar --numeric-owner --acls --xattrs -cpf "$backup_dir/state.tar" -C /home/yes .hermes
   sudo tar -tf "$backup_dir/state.tar" >/dev/null
   sed -i "s|^\([[:space:]]*image:[[:space:]]*\)ghcr\.io/trainguyenvan/hermes-agent-ssh:.*$|\1$candidate|" docker-compose.yml
   docker compose up -d gateway
   ```

3. Compare the running image with the verified candidate using
   `docker inspect -f '{{.Image}}' hermes` and
   `docker image inspect -f '{{.Id}}' "$candidate"`. Check Telegram and
   Zalo with a test message on each, sign in to the dashboard, query
   `/v1/models` on the loopback API with the configured bearer key, and
   connect over SSH using the command below.

### Rollback

If a required check fails, stop the candidate before touching the state.
Restore the archive into a staging directory first. Keep the candidate's
migrated state available for inspection.

```sh
set -e
docker compose stop gateway
sudo tar -tf "$backup_dir/state.tar" >/dev/null
docker image inspect "$previous_image" >/dev/null 2>&1 || docker pull "$previous_image"
restore_dir=$(mktemp -d /home/yes/hermes-restore-XXXXXXXX)
sudo tar --numeric-owner --acls --xattrs -xpf "$backup_dir/state.tar" -C "$restore_dir"
test -d "$restore_dir/.hermes"
mv /home/yes/.hermes "$restore_dir/candidate-state"
mv "$restore_dir/.hermes" /home/yes/.hermes
sed -i "s|^\([[:space:]]*image:[[:space:]]*\)ghcr\.io/trainguyenvan/hermes-agent-ssh:.*$|\1$previous_image|" docker-compose.yml
docker compose up -d gateway
```

Repeat the live service checks after rollback.

Connect from another device on the tailnet with an SSH key authorized on the
host:

```sh
ssh -p 2222 hermes@node0
```

Use `hermes@100.85.59.117` if the hostname does not resolve. SFTP uses the
same address and port. The SSH server runs inside the container.

| File | Purpose |
|---|---|
| `AGENTS.md` | the runbook |
| `docker-compose.yml` | the deployment — image, resource limits and mounts |
| `Dockerfile`, `sshd/` | add SSH to the upstream image |
| `.env.example` | template for compose secrets (real `.env` gitignored) |
| `.gitignore` | keeps `.env` out of git |

Install record: `~/.opencode/plan/install-hermes-agent.md`.
