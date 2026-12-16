#!/bin/sh
set -eu

repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
upstream=https://github.com/NousResearch/hermes-agent.git
platform=linux/amd64
requested=${1-}

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && ! printf '%s\n' "$requested" | grep -Eq '^[0-9a-f]{40}$'; }; then
    echo "Usage: $0 [full-commit-sha]" >&2
    exit 2
fi

exec 9<"$repo"
flock 9
checkout=$(mktemp -d)
smoke=
cleanup() {
    if [ -n "$smoke" ]; then
        docker rm -fv "$smoke" >/dev/null 2>&1 || true
    fi
    rm -rf "$checkout"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

git init -q "$checkout"
git -C "$checkout" remote add origin "$upstream"
if [ -z "$requested" ]; then
    git -C "$checkout" fetch -q --depth=1 origin refs/heads/main
else
    git -C "$checkout" fetch -q --filter=blob:none origin refs/heads/main
    if ! git -C "$checkout" merge-base --is-ancestor "$requested" FETCH_HEAD; then
        echo "Commit is not reachable from upstream main: $requested" >&2
        exit 2
    fi
fi
revision=${requested:-$(git -C "$checkout" rev-parse FETCH_HEAD)}
base="hermes-upstream:$revision"
candidate="hermes-agent-ssh:$revision"

# The candidate is not a function of the revision alone: .dockerignore limits
# the build context to Dockerfile and sshd/, and those can change without a new
# commit. Key reuse on both, so an edited context is rebuilt instead of silently
# reusing the previous image. Uncommitted edits are included on purpose - this
# checks a working tree, not git.
context_hash=$(
    cd "$repo"
    { sha256sum Dockerfile .dockerignore
      find sshd -type f | LC_ALL=C sort | while IFS= read -r file; do sha256sum "$file"; done
    } | sha256sum | cut -d' ' -f1
)
if [ -n "$(git -C "$repo" status --porcelain -- Dockerfile .dockerignore sshd)" ]; then
    echo "Note: build context has uncommitted changes; the image is not reproducible from $revision." >&2
fi

image_matches() {
    docker image inspect "$1" >/dev/null 2>&1 || return 1
    [ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$1")" = "$revision" ] || return 1
    [ "$(docker image inspect --format '{{index .Config.Labels "dev.hermes.context-sha256"}}' "$1")" = "$context_hash" ]
}

if image_matches "$candidate"; then
    echo "Reusing $candidate (context $context_hash)"
else
    if ! docker image inspect "$base" >/dev/null 2>&1; then
        git -C "$checkout" checkout -q --detach "$revision"
        # Default builder on purpose. A docker-container builder keeps the image
        # in its own store, so --load streams every layer back through this
        # process: 5 GB of client-side work that dies if the client stalls under
        # memory pressure. The docker driver writes straight to the image store.
        docker buildx build --platform "$platform" --load \
            --build-arg HERMES_BOT_DESKTOP=0 --tag "$base" "$checkout"
    fi
    docker buildx build --platform "$platform" --load \
        --build-arg "HERMES_BASE_IMAGE=$base" \
        --label "org.opencontainers.image.revision=$revision" \
        --label "dev.hermes.context-sha256=$context_hash" \
        --tag "$candidate" "$repo"
fi

if ! image_matches "$candidate"; then
    echo "Candidate does not match $revision at context $context_hash" >&2
    exit 1
fi
docker run --rm --network bridge --entrypoint hermes "$candidate" --version
# SSH uses the production tailnet address. Allow that bind only within this
# container's network namespace, with no published ports.
smoke=$(docker run -d --network bridge --sysctl net.ipv4.ip_nonlocal_bind=1 \
    -e HERMES_DASHBOARD=1 -e HERMES_DASHBOARD_HOST=127.0.0.1 \
    -e HERMES_DASHBOARD_PORT=9119 \
    -e API_SERVER_ENABLED=true -e API_SERVER_HOST=127.0.0.1 \
    -e API_SERVER_PORT=8642 -e API_SERVER_KEY=isolated-smoke-test \
    "$candidate" gateway run)

docker exec "$smoke" sh -eu -c '
    mkdir -p /run/sshd /etc/ssh/hostkeys
    ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/hostkeys/ssh_host_ed25519_key
    /usr/sbin/sshd -t -f /etc/ssh/hermes_sshd_config
'

attempt=0
until docker exec "$smoke" sh -ec '
    curl -fsS --max-time 3 http://127.0.0.1:9119/ >/dev/null
    curl -fsS --max-time 3 -H "Authorization: Bearer isolated-smoke-test" http://127.0.0.1:8642/v1/models >/dev/null
' 2>/dev/null; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 120 ] || [ "$(docker inspect -f '{{.State.Running}}' "$smoke")" != true ]; then
        docker logs --tail 100 "$smoke" >&2
        exit 1
    fi
    sleep 2
done

printf 'Verified %s (%s, context %s)\n' "$candidate" \
    "$(docker image inspect -f '{{.Id}}' "$candidate")" "$(printf '%s' "$context_hash" | cut -c1-12)"
