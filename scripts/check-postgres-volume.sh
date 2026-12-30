#!/usr/bin/env bash
# Refuse to start the stack on a database that is not there yet.
#
# A Postgres major bump points compose at a new, empty volume. Starting anything on
# it before the upgrade script has filled it would serve an empty site.
set -euo pipefail
cd "$(dirname "$0")/.."

docker compose config --services | grep -x postgres >/dev/null || exit 0 # the AI preview uses beta's

project="$(docker compose config | sed -n 's/^name: //p')"
volume="${project}_$(docker compose config --volumes | grep -E '^postgres[0-9]+$')"
image="$(docker compose config --images postgres)"
older="$(docker volume ls -q | grep -E "^${project}_postgres[0-9]*$" | grep -vxF "$volume" || true)"

if [[ "$image" != *:"${volume##*postgres}"* ]]; then
    echo "Compose would start ${image} on ${volume}. Remove POSTGRES_IMAGE from .env." >&2
elif [ -e backups/postgres-upgrade/INCOMPLETE ]; then
    echo "A PostgreSQL upgrade is running, or was killed. Run it (again): just postgres-upgrade-18-to-19" >&2
elif [ -n "$older" ] && ! docker volume inspect "$volume" >/dev/null 2>&1; then
    echo "This version needs a newer PostgreSQL, and your data is still in the older one (${older//$'\n'/, })." >&2
    echo "Follow docs/postgresql-19-upgrade.md, then run this again." >&2
    echo "To start with an empty site instead, remove the old volume with docker volume rm." >&2
else
    exit 0
fi
echo "Nothing was changed." >&2
exit 1
