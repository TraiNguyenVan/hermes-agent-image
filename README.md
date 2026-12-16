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

docker compose pull               # fetch the pinned image from GHCR
docker compose up -d              # replace the container
```

## Build an upstream commit

The image is built on GitHub Actions, not on this host.
`.github/workflows/build-image.yml` pins an upstream commit, builds both layers,
pushes `ghcr.io/trainguyenvan/hermes-agent-ssh:<commit>` to GHCR, and boots the
result to check that it serves before the tag is trusted. It runs daily at
03:17 UTC on its own, so dispatching is only for building immediately or for
pinning a commit.

```sh
cd ~/hermes-container

gh workflow run build-image.yml                     # current upstream main
gh workflow run build-image.yml -f sha=<40-char>    # one specific commit
gh run watch "$(gh run list --workflow=build-image.yml -L1 \
    --json databaseId -q '.[0].databaseId')" --exit-status
```

Cold ~14 min, warm ~6 min. The run summary prints the finished tag. Every image
carries `org.opencontainers.image.revision` (upstream commit) and
`dev.hermes.context-sha256` (build context), so what is deployed is identifiable.
`:latest` follows main's head only — a pinned older commit publishes just its own
tag, never moving `latest` backwards.

Nothing is compiled locally, so `docker-compose.yml` names the published tag
directly and carries no `build:` section. It follows `:latest`, which only ever
moves to main's head, so a routine deploy is `docker compose pull` then
`docker compose up -d`. To deploy one specific commit instead — or to roll back
— use the cutover below, which pins the image line to that commit's tag.

### Offline build

`scripts/build-upstream.sh` builds and verifies the same two layers on this
host, without a runner or a registry. Use it when GHCR is unreachable.

Run from this repository on the Docker host. The build runs on the default
BuildKit builder, so the upstream image lands directly in the local image store
with no client-side export. It adds this repository's packages and SSH
configuration, then verifies the result in a disposable container.

```sh
./scripts/build-upstream.sh              # pin the current upstream main
./scripts/build-upstream.sh "$revision"  # use a full SHA already on main
```

The script prints the verified `hermes-agent-ssh:<sha>` tag and image ID. That
tag is local, so deploying it means pointing `image:` at `hermes-agent-ssh:<sha>`
instead of the GHCR ref; the cutover below rewrites either form. The image's OCI
revision label still identifies the checkout it came from. Reuse is keyed on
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

Cutover assumes a gateway container is already running, because it captures the
running image to roll back to. Starting cold from nothing — no `hermes`
container to inspect — is simply `docker compose pull && docker compose up -d`
with the tag already in `docker-compose.yml`; skip to that and keep the state
backup.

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
   sed -i "s|^\([[:space:]]*image:[[:space:]]*\).*hermes-agent-ssh:.*$|\1$candidate|" docker-compose.yml
   grep -qF "image: $candidate" docker-compose.yml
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
sed -i "s|^\([[:space:]]*image:[[:space:]]*\).*hermes-agent-ssh:.*$|\1$previous_image|" docker-compose.yml
grep -qF "image: $previous_image" docker-compose.yml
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

## Build the light desktop client

The Electron **light** client (remote-gateway shell, no Python runtime) is built
the same way, by `.github/workflows/build-light.yml`, and published as a GitHub
release rather than an artifact, so it does not expire.

```sh
gh workflow run build-light.yml -f sha=<40-char>
gh run watch "$(gh run list --workflow=build-light.yml -L1 \
    --json databaseId -q '.[0].databaseId')" --exit-status
```

One release per commit, tagged `light-<sha7>`; a commit is published once and a
rerun refuses to overwrite it. The run builds with upstream's own
`scripts/build-bundle.sh --variant light`, unpacks the AppImage to check that it
really carries the identity the commit suffix promises (`Hermes Light <sha7>`,
`com.nousresearch.hermes-light-<sha7>`, that window class), and attaches the
AppImage plus its sha256. Publishing is a separate job that holds the only
write token, re-checks that digest against the build's, and refuses to overwrite
an existing release.

Upstream publishes no light artifact — every release lane in
`NousResearch/hermes-agent` hardcodes `--variant bundled` — so these releases are
the only packaged light builds. They are **unofficial**: built from MIT-licensed
source here, not a NousResearch release, and carrying no upstream signature.

Install on the desktop host with `hermes-light-install` and no argument, which
takes the newest published release, downloads it, checks the digest, re-checks
the identity, moves the old payload to
`~/.local/opt/hermes-light-8d035413.backup-<old>-before-<new>`, carries the user
data over, rewrites the launcher, rotates old backups, then starts the app and
waits for its window. Naming a `<sha7>` pins an exact commit; when the newest
release is already installed the installer says so and exits.
`~/.local/bin/hermes-light-build` still builds from a local checkout when
Actions is unreachable.

The workflow runs daily at 04:43 UTC, an hour after the image build, so both
lanes normally land on the same upstream commit. It still makes one release per
upstream commit, and a run for a commit that is already published skips the
build and succeeds, so a green run means "already current" and the scheduled
job does not go red every day after the first one.
