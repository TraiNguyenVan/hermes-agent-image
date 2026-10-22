#!/bin/sh
# update.sh - safely update the Hermes container image.
#
# The image is the only thing that changes on an update; ~/.hermes is a bind
# mount and survives untouched. But an image swap is not a no-op: the new
# image may ship a different config schema, a different dependency
# generation, or a different set of bundled skills, and stage2 rewrites parts
# of ~/.hermes on boot. This script makes that sequence observable and
# reversible.
#
# Usage:
#   update.sh check              show current vs latest, no changes
#   update.sh rehearsal [TAG]    dry-run the new image against a COPY of the
#                                data volume, then discard the copy
#   update.sh apply [TAG]        backup -> pull -> recreate -> verify
#   update.sh rollback [DIGEST]  go back to a previously working image
#
# TAG defaults to `stable`. It may be a version tag (v0.22.4) or a digest.
#
# Why the rehearsal exists: `docker compose up -d` on a new image touches the
# LIVE data volume. If the new image's stage2 hook rewrites config.yaml in a
# way you cannot live with, the container is already running on the bad
# config. The rehearsal runs the same image against a copy first, so the
# live volume is only ever touched by an image you have already seen boot
# cleanly.
#
# Exit codes: 0 ok, 1 usage, 2 preflight failed, 3 verify failed (rolled
# back automatically), 4 manual intervention needed.

set -eu

COMPOSE_DIR=/home/yes/hermes-container
HERMES_HOME=/home/yes/.hermes
BACKUP_DIR=/home/yes/backups/hermes-updates
IMAGE=nousresearch/hermes-agent
CONTAINER=hermes

# The compose file's image reference. We rewrite it to a digest so the
# running container is pinned to exactly one image, and `docker compose
# up` can never silently drift to a newer build.
compose_image_ref() {
    sed -n 's|^    image: .*|    image: '"$IMAGE"'@'"$1"'|p' \
        "$COMPOSE_DIR/docker-compose.yml" | head -1
}

current_digest() {
    docker inspect "$CONTAINER" --format '{{.Image}}' 2>/dev/null
}

current_version() {
    docker exec "$CONTAINER" hermes --version 2>/dev/null | head -1
}

preflight() {
    rc=0
    printf '%s\n' "--- preflight ---"

    if [ ! -f "$COMPOSE_DIR/docker-compose.yml" ]; then
        echo "FAIL: compose file missing"
        return 1
    fi

    # The container must be the only gateway on this data volume. A second
    # gateway against the same ~/.hermes corrupts state.db.
    others=$(docker ps --format '{{.Names}}' --filter ancestor="$IMAGE" \
        --filter "name=^${CONTAINER}$" | grep -v "^${CONTAINER}$" | tr '\n' ' ')
    if [ -n "${others// /}" ]; then
        echo "FAIL: other hermes containers running: $others"
        echo "      stop them first; two gateways on one data volume corrupt state.db"
        rc=1
    fi

    # Disk: a new image is ~4.6 GB and the old one is kept for rollback.
    # BusyBox df (Alpine) has no --output, so parse `df -BG /` directly.
    avail_gb=$(df -BG / 2>/dev/null | awk 'NR==2 {gsub(/[^0-9]/,"",$4); print $4}')
    if [ "${avail_gb:-0}" -lt 12 ]; then
        echo "FAIL: only ${avail_gb} GB free; an update needs ~5 GB for the new"
        echo "      image plus ~4.6 GB to keep the old one for rollback"
        rc=1
    else
        echo "ok: ${avail_gb} GB free"
    fi

    # The data volume must be readable and the config present.
    if [ ! -f "$HERMES_HOME/config.yaml" ]; then
        echo "FAIL: $HERMES_HOME/config.yaml missing"
        rc=1
    else
        echo "ok: config.yaml present ($(wc -c < "$HERMES_HOME/config.yaml") bytes)"
    fi

    # Secrets must survive an update: they live in the bind mount, so this
    # is a sanity check, not a real risk.
    for s in TELEGRAM_BOT_TOKEN NINEROUTER_API_KEY GROQ_API_KEY API_SERVER_KEY; do
        if grep -q "^$s=..*" "$HERMES_HOME/.env" 2>/dev/null; then
            echo "ok: $s present"
        else
            echo "WARN: $s missing from $HERMES_HOME/.env"
        fi
    done

    return $rc
}

backup_data() {
    stamp=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$BACKUP_DIR"

    # Fast, consistent snapshot of the critical state (config, state.db,
    # .env, auth, cron). Takes ~4 s and is the thing you actually need to
    # restore if a schema migration rewrites config.yaml badly.
    docker exec "$CONTAINER" hermes backup --quick -l "pre-update-$stamp" \
        >/dev/null 2>&1 || true

    # Copy the small files that matter, out of the container, so they
    # survive even if the volume itself is damaged.
    tar czf "$BACKUP_DIR/critical-$stamp.tgz" \
        -C "$HERMES_HOME" config.yaml .env auth.json SOUL.md memories \
        channel_directory.json 2>/dev/null || true

    # Record exactly what was running, so rollback is a single command.
    {
        echo "stamp=$stamp"
        echo "image_digest=$(current_digest)"
        echo "image_ref=$(docker inspect "$CONTAINER" --format '{{.Config.Image}}')"
        echo "version=$(current_version)"
        echo "compose_image_line=$(grep '^    image:' "$COMPOSE_DIR/docker-compose.yml")"
    } > "$BACKUP_DIR/state-$stamp.txt"

    # Informational output goes to stderr: this function's stdout is
    # captured by the caller to get the stamp back.
    {
        echo "backed up:"
        echo "  $BACKUP_DIR/critical-$stamp.tgz"
        echo "  $BACKUP_DIR/state-$stamp.txt"
    } >&2
    echo "$stamp"
}

# Run a candidate image against a COPY of the live data volume. The copy
# keeps ~/.hermes untouched; the candidate image's stage2 hook runs for
# real, so config migration, dependency refresh and skill sync all execute
# against the copy and we can see what they do.
rehearsal() {
    tag="${1:-stable}"
    copy="$HERMES_HOME-rehearse"

    echo "--- rehearsal: $IMAGE:$tag against a copy of $HERMES_HOME ---"
    rm -rf "$copy"
    mkdir -p "$copy"

    # Hardlink the bulky, regenerable trees (installs/, cache/): they cost
    # no disk and stage2 does not write into them.
    for d in installs cache; do
        [ -d "$HERMES_HOME/$d" ] && cp -al "$HERMES_HOME/$d" "$copy/$d" 2>/dev/null || true
    done
    # Real copies for everything the boot will rewrite.
    for item in config.yaml .env auth.json state.db state.db-wal state.db-shm \
                SOUL.md memories skills profiles plugins vault \
                channel_directory.json gateway_state.json; do
        [ -e "$HERMES_HOME/$item" ] && cp -a "$HERMES_HOME/$item" "$copy/" 2>/dev/null || true
    done

    before=$(md5sum "$copy/config.yaml" | cut -d' ' -f1)
    before_ver=$(grep '^_config_version' "$copy/config.yaml" | head -1)

    # Strip the Telegram token: a rehearsal must not fight the live bot for
    # the same getUpdates stream, and it must not send or receive messages.
    sed -i '/^TELEGRAM_BOT_TOKEN=/d' "$copy/.env" 2>/dev/null || true

    out=$(docker run --rm --name hermes-rehearse \
        -v "$copy:/opt/data" \
        -e HERMES_UID=1000 -e HERMES_GID=1000 \
        -e API_SERVER_ENABLED=false -e HERMES_DASHBOARD=0 \
        "$IMAGE:$tag" \
        hermes -z "reply with exactly: PONG" 2>&1 || true)

    echo "$out" | grep -E '^\[stage2\]|^\[config-migrate\]|ModuleNotFound|Traceback|ERROR' \
        | sed 's/^/  /' || true

    after=$(md5sum "$copy/config.yaml" | cut -d' ' -f1)
    after_ver=$(grep '^_config_version' "$copy/config.yaml" | head -1)

    echo
    echo "--- rehearsal result ---"
    if echo "$out" | grep -q 'PONG'; then
        echo "ok: agent responded (PONG)"
    else
        echo "FAIL: agent did not respond"
        rm -rf "$copy"
        return 1
    fi
    if echo "$out" | grep -q 'ModuleNotFoundError'; then
        echo "FAIL: a plugin dependency is missing in the new image"
        rm -rf "$copy"
        return 1
    fi
    if [ "$before" = "$after" ]; then
        echo "ok: config.yaml unchanged ($before_ver)"
    else
        echo "CHANGED: config.yaml was rewritten ($before_ver -> $after_ver)"
        echo "         diff:"
        diff <(tar xzOf "$HERMES_HOME/../.hermes/config.yaml" 2>/dev/null || cat "$HERMES_HOME/config.yaml") \
             "$copy/config.yaml" 2>/dev/null | head -40 | sed 's/^/         /' || true
    fi

    rm -rf "$copy"
    echo "rehearsal copy discarded"
}

apply() {
    tag="${1:-stable}"

    preflight || return 2

    echo
    echo "--- pulling $IMAGE:$tag ---"
    docker pull "$IMAGE:$tag" || return 2

    new_digest=$(docker inspect "$IMAGE:$tag" --format '{{.Id}}')
    old_digest=$(current_digest)
    if [ "$new_digest" = "$old_digest" ]; then
        echo "ok: already on that image ($new_digest)"
        return 0
    fi

    echo
    echo "--- backup ---"
    stamp=$(backup_data)

    echo
    echo "--- recreating container ---"
    # Pin the compose file to the exact digest. Without this, `stable`
    # would drift to whatever upstream published next, and rollback would
    # have nothing to roll back to.
    digest_ref=$(docker inspect "$IMAGE:$tag" --format '{{index .RepoDigests 0}}')
    sed -i "s|^    image: .*|    image: $digest_ref|" "$COMPOSE_DIR/docker-compose.yml"
    echo "pinned compose to $digest_ref"

    # Stop before recreating: two gateways against one data volume
    # corrupt state.db, and the old one holds 9119/8642.
    cd "$COMPOSE_DIR"
    docker compose up -d --force-recreate 2>&1 | tail -3

    echo
    echo "--- waiting for boot ---"
    ok=0
    i=0
    while [ "$i" -lt 90 ]; do
        if docker logs "$CONTAINER" 2>&1 | grep -q 'Connected to Telegram'; then
            ok=1
            echo "ok: telegram connected after $((i * 2)) s"
            break
        fi
        sleep 2
        i=$((i + 1))
    done

    if [ "$ok" != 1 ]; then
        echo "FAIL: Telegram did not connect within 180 s"
        docker logs "$CONTAINER" 2>&1 | tail -30
        rollback_to "$old_digest" "$stamp"
        return 3
    fi

    echo
    echo "--- verifying ---"
    verify || { rollback_to "$old_digest" "$stamp"; return 3; }

    echo
    echo "--- update complete ---"
    echo "  old: $old_digest"
    echo "  new: $new_digest"
    echo "  rollback with: update.sh rollback $old_digest"
    return 0
}

verify() {
    rc=0

    ver=$(current_version)
    echo "version: $ver"
    case "$ver" in
        *Hermes*) echo "ok: binary runs" ;;
        *) echo "FAIL: binary does not run"; rc=1 ;;
    esac

    # A malformed config.yaml does NOT crash Hermes -- it falls back to
    # built-in defaults with a warning. That is the dangerous failure: the
    # gateway comes up "healthy" but with no model, no providers and no
    # Telegram, and nothing in `docker compose ps` looks wrong. Check the
    # config parses BEFORE trusting any status output.
    if docker exec "$CONTAINER" hermes config check >/tmp/hermes-config-check.$$ 2>&1; then
        echo "ok: config.yaml parses"
    else
        echo "FAIL: config.yaml does not parse"
        sed 's/^/      /' /tmp/hermes-config-check.$$ | head -5
        rc=1
    fi
    rm -f /tmp/hermes-config-check.$$

    if docker exec "$CONTAINER" hermes status 2>&1 | grep -q 'Gateway:.*running'; then
        echo "ok: gateway running"
    else
        echo "FAIL: gateway not running"; rc=1
    fi

    # The model must be SET. "(not set)" means Hermes fell back to defaults.
    if docker exec "$CONTAINER" hermes status 2>&1 | grep -q 'Model:.*(not set)'; then
        echo "FAIL: model is (not set) -- Hermes is on default settings"
        rc=1
    fi

    if docker exec "$CONTAINER" hermes status 2>&1 | grep -q 'Telegram'; then
        echo "ok: telegram platform attached"
    else
        echo "FAIL: telegram platform missing"; rc=1
    fi

    # The model the user actually uses must still answer.
    if docker exec "$CONTAINER" hermes -z "reply with exactly: PONG" 2>&1 | grep -q PONG; then
        echo "ok: default model responds"
    else
        echo "FAIL: default model did not respond"; rc=1
    fi

    # The ninerouter allowlist (incl. Gemini 3.8) must survive.
    for m in ag/gemini-3.8-flash-medium; do
        if docker exec "$CONTAINER" hermes -z "reply with exactly: PONG" \
            -m "$m" --provider ninerouter 2>&1 | grep -q PONG; then
            echo "ok: $m responds"
        else
            echo "FAIL: $m did not respond"; rc=1
        fi
    done

    # Dashboard and API must answer.
    dash=$(curl -s -o /dev/null -w '%{http_code}' -m 10 http://100.85.59.117:9119/login || echo 000)
    if [ "$dash" = "200" ]; then echo "ok: dashboard 200"; else echo "FAIL: dashboard $dash"; rc=1; fi

    key=$(grep '^API_SERVER_KEY=' "$HERMES_HOME/.env" | cut -d= -f2-)
    api=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H "Authorization: Bearer $key" \
        http://127.0.0.1:8642/v1/models || echo 000)
    if [ "$api" = "200" ]; then echo "ok: api 200"; else echo "FAIL: api $api"; rc=1; fi

    # The config must still have our model block and the ninerouter allowlist.
    if grep -q '^_config_version' "$HERMES_HOME/config.yaml"; then
        echo "ok: config version $(grep '^_config_version' "$HERMES_HOME/config.yaml" | head -1)"
    else
        echo "FAIL: config.yaml lost its version stamp"; rc=1
    fi
    if grep -q 'ag/gemini-3.8-flash-medium' "$HERMES_HOME/config.yaml"; then
        echo "ok: ninerouter model allowlist intact"
    else
        echo "FAIL: ninerouter model allowlist missing from config.yaml"; rc=1
    fi

    # RAM cap must still be enforced.
    lim=$(docker inspect "$CONTAINER" --format '{{.HostConfig.Memory}}')
    if [ "$lim" = "2684354560" ]; then
        echo "ok: RAM cap 2.5 GB enforced"
    else
        echo "FAIL: RAM cap is $lim, expected 2684354560"; rc=1
    fi

    return $rc
}

rollback_to() {
    digest="$1"
    stamp="${2:-}"
    echo
    echo "--- rolling back to $digest ---"
    cd "$COMPOSE_DIR"
    # Restore the digest that was recorded before the update.
    saved=$(grep -h 'image_digest=' "$BACKUP_DIR"/state-*.txt 2>/dev/null | tail -1 | cut -d= -f2)
    if [ -n "$saved" ]; then
        digest="$saved"
        echo "using recorded pre-update digest $digest"
    fi
    ref=$(docker inspect "$digest" --format '{{index .RepoDigests 0}}' 2>/dev/null || true)
    if [ -z "$ref" ]; then
        # Not a local image with a repo digest: reference it by id.
        ref="$IMAGE@sha256:${digest#sha256:}"
    fi
    sed -i "s|^    image: .*|    image: $ref|" "$COMPOSE_DIR/docker-compose.yml"
    docker compose up -d --force-recreate 2>&1 | tail -2
    echo "rolled back. Check: docker exec hermes hermes status"
    if [ -n "$stamp" ]; then
        echo "If the config was migrated badly, restore it too:"
        echo "  tar xzf $BACKUP_DIR/critical-$stamp.tgz -C $HERMES_HOME"
    else
        echo "Config backups in $BACKUP_DIR (critical-<stamp>.tgz)."
    fi
}

rollback_cmd() {
    digest="${1:-}"
    if [ -z "$digest" ]; then
        echo "available digests:"
        ls -1 "$BACKUP_DIR"/state-*.txt 2>/dev/null | while read -r f; do
            echo "  $(basename "$f"):"
            sed 's/^/    /' "$f"
        done
        echo
        echo "usage: update.sh rollback <digest>"
        exit 1
    fi
    rollback_to "$digest" ""
}

check() {
    echo "--- current ---"
    echo "image:   $(docker inspect "$CONTAINER" --format '{{.Config.Image}}')"
    echo "digest:  $(current_digest)"
    echo "version: $(current_version)"
    echo "compose: $(grep '^    image:' "$COMPOSE_DIR/docker-compose.yml")"
    echo
    echo "--- available tags ---"
    curl -s "https://hub.docker.com/v2/repositories/nousresearch/hermes-agent/tags?page_size=12" \
        | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
    for r in d.get('results',[]):
        print(f\"  {r['name']:<28} {r.get('last_updated','')[:19]}\")
except Exception as e:
    print('  (registry query failed:', e, ')')
" 2>/dev/null || echo "  (registry unreachable)"
    echo
    echo "--- local images ---"
    docker images --format '{{.Repository}}:{{.Tag}} {{.ID}} {{.Size}}' | grep hermes-agent | sed 's/^/  /'
}

case "${1:-}" in
    check)     check ;;
    verify)    verify ;;
    rehearsal) rehearsal "${2:-stable}" ;;
    apply)     apply "${2:-stable}" ;;
    rollback)  rollback_cmd "${2:-}" ;;
    *) echo "usage: $0 {check|verify|rehearsal [TAG]|apply [TAG]|rollback [DIGEST]}"; exit 1 ;;
esac
