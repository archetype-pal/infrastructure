#!/usr/bin/env bash
# Deploy pinned images on the host, rolling back the pins if the result is unhealthy.
#
#   scripts/deploy.sh BACKEND_IMAGE FRONTEND_IMAGE [--if-changed]
#
# Run from anywhere on the host; it works in the infrastructure checkout. Image
# pins live in .env (compose interpolation), so pin by digest for exact rollback.
# --if-changed exits early when both pins already match (the poll timer).
set -euo pipefail
cd "$(dirname "$0")/.."

# One deploy at a time: the poll timer, a push-triggered run and a manual run
# must not interleave. A waiter reads the pins only once it holds the lock, so
# an --if-changed run that queued behind a deploy of the same images is a no-op.
exec 9>/run/lock/archetype-deploy.lock
flock -w 1800 9 || { echo "Another deploy is still running after 30 minutes." >&2; exit 1; }

backend="$1"
frontend="$2"
mode="${3:-}"

pin() { grep -E "^$1=" .env | tail -n1 | cut -d= -f2-; }
set_pin() {
    if grep -qE "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >>.env; fi
}

prev_backend="$(pin BACKEND_IMAGE || true)"
prev_frontend="$(pin FRONTEND_IMAGE || true)"

if [ "$mode" = "--if-changed" ] && [ "$backend" = "$prev_backend" ] && [ "$frontend" = "$prev_frontend" ]; then
    echo "Pins unchanged; nothing to deploy."
    exit 0
fi

domain="$(grep -E '^DOMAIN=' env_file | tail -n1 | cut -d= -f2- | tr -d '"')"

smoke() {
    # Through nginx with the public Host header, as Cloudflare sends it.
    for path in /api/v1/version/ /; do
        docker compose exec -T nginx wget -q -O /dev/null --header "Host: $domain" "http://127.0.0.1$path" ||
            { echo "Smoke test failed: $path" >&2; return 1; }
    done
}

# nginx resolves the api/frontend upstreams once at startup, so a recreated
# container leaves it proxying to a dead IP (502). Restart it after every up.
up() {
    docker compose up -d --remove-orphans --wait --wait-timeout 300
    docker compose restart nginx
    docker compose up -d --wait --wait-timeout 120 nginx cloudflared
}

deploy() {
    set_pin BACKEND_IMAGE "$1"
    set_pin FRONTEND_IMAGE "$2"
    # Digest-pinned images never count as dangling, so -a. Images still in use,
    # including the rollback pins, are kept.
    docker image prune -a -f --filter "until=72h" >/dev/null
    docker compose pull --quiet
    up
    # `docker compose run` inside these recipes reads stdin; detach it so a
    # caller's piped input (ssh 'bash -s' < script) is not swallowed.
    just migrate </dev/null
    just collectstatic </dev/null
    # Apply the search index settings (filterable/sortable attributes) so a
    # facet the new image adds never 400s. Idempotent, seconds, no reindex:
    # a document-shape change still needs `just reindex` by hand.
    just setup-search-indexes </dev/null
    smoke
}

# A Postgres major bump points compose at a new volume. Bringing the stack up
# before the upgrade script has filled it would serve an empty database, so
# stop here, before any container changes (docs/postgresql-19-upgrade.md).
project="$(docker compose config | sed -n 's/^name: //p')"
pg_volume="$(docker compose config --volumes | grep -E '^postgres[0-9]+$')"
if ! docker volume inspect "${project}_${pg_volume}" >/dev/null 2>&1 &&
    docker volume ls -q | grep -qE "^${project}_postgres[0-9]*$"; then
    echo "Volume ${project}_${pg_volume} does not exist but an older Postgres volume does." >&2
    echo "Run the Postgres major upgrade before deploying; nothing was changed." >&2
    exit 1
fi

echo "Deploying backend=$backend frontend=$frontend"
# Bash ignores `set -e` inside a function called as an `if` or `||` condition,
# so a failed migration would carry on to "Deploy OK". Run the steps in a
# subshell with errexit on instead, and read its status afterwards.
set +e
(
    set -e
    deploy "$backend" "$frontend"
)
status=$?
set -e
if [ "$status" -eq 0 ]; then
    echo "Deploy OK."
    exit 0
fi

echo "Deploy failed." >&2
if [ -n "$prev_backend" ] && [ -n "$prev_frontend" ]; then
    echo "Rolling back to backend=$prev_backend frontend=$prev_frontend" >&2
    set_pin BACKEND_IMAGE "$prev_backend"
    set_pin FRONTEND_IMAGE "$prev_frontend"
    up || true
fi
exit 1
