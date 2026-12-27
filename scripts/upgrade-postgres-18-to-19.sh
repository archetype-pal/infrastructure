#!/usr/bin/env bash
# Copy the PostgreSQL 18 volume into a new PostgreSQL 19 volume: every database, role
# and password. The old volume is only read. See docs/postgresql-19-upgrade.md.
#
# If anything fails, or on Ctrl-C, the unfinished volume is removed and the containers
# that were stopped are started again, still on PostgreSQL 18.
#
#   scripts/upgrade-postgres-18-to-19.sh [--yes]
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
setting() { docker compose config postgres | sed -n "s/^      $1: //p" | head -n1 | tr -d "\"'"; }

case "${1:-}" in
    --yes) assume_yes=true ;;
    "") assume_yes=false ;;
    *) die "Usage: $0 [--yes]" ;;
esac

# One upgrade at a time, and no deploy meanwhile: this is deploy.sh's lock.
if [ -w /run/lock ]; then
    exec 9>/run/lock/archetype-deploy.lock
    flock -n 9 || die "A deploy or another upgrade is running; try again once it has finished."
fi

# As compose resolves them, from .env and the shell.
project="$(docker compose config | sed -n 's/^name: //p')"
image="$(docker compose config --images postgres)"
user="$(setting POSTGRES_USER)"
old="${project}_postgres18"
new="${project}_postgres19"
old_image=postgres:18.7-bookworm
work=backups/postgres-upgrade
marker="$work/INCOMPLETE" # scripts/check-postgres-volume.sh looks for it
dump_dir="$work/$(date +%Y%m%dT%H%M%S)"

[[ "$image" == *:19* ]] || die "Compose would start ${image}, not PostgreSQL 19. Remove POSTGRES_IMAGE from .env."
docker volume inspect "$old" >/dev/null 2>&1 || die "There is no ${old} volume to upgrade."
version="$(docker run --rm -v "$old:/v:ro" "$old_image" cat /v/18/docker/PG_VERSION)"
[ "$version" = 18 ] || die "${old} holds PostgreSQL ${version:-unknown} data, not 18."
if docker volume inspect "$new" >/dev/null 2>&1 && [ ! -e "$marker" ]; then
    die "${new} already exists, so nothing was changed. If the upgrade has been done, there is nothing to do.
If the stack was started too early and the site is empty, run: docker compose down && docker volume rm ${new}"
fi
mkdir -p "$dump_dir" 2>/dev/null ||
    die "Cannot write to ${work}. Docker creates backups/ as root; run: sudo chown $(id -un) backups"

echo "Copies ${old} (PostgreSQL 18) into ${new} (${image})."
echo "The site is down meanwhile. ${old} is kept."
if [ "$assume_yes" = false ]; then
    read -r -p 'Type "upgrade" to continue: ' reply
    [ "$reply" = upgrade ] || die "Aborted; nothing was changed."
fi

say "Fetching ${image}"
docker pull -q "$image"

old_container="${project}-upgrade-from-18"
new_container="${project}-upgrade-to-19"
stopped="$(docker compose ps -q api celery pg_backup postgres)"

finished=false
finish() {
    status=$?
    set +e # with the terminal gone every echo fails, and the undo must still run
    trap - EXIT
    trap '' HUP INT TERM PIPE
    docker stop -t 60 "$old_container" "$new_container" >/dev/null 2>&1 || true
    docker rm -f "$old_container" "$new_container" >/dev/null 2>&1 || true
    [ "$finished" = true ] && exit 0
    echo "ERROR: the upgrade did not finish. ${old} still has all your data." >&2
    if ! docker volume inspect "$new" >/dev/null 2>&1 || docker volume rm "$new" >/dev/null; then rm -f "$marker"; fi
    if [ -n "$stopped" ] && docker start $stopped >/dev/null; then
        docker compose restart nginx >/dev/null 2>&1 || true # it keeps the old addresses
        echo "What was stopped is running again, as before. Fix the cause above, then run this again." >&2
    fi
    exit $((status ? status : 1))
}
trap finish EXIT
trap 'exit 130' HUP INT TERM PIPE

say "Stopping what uses the database"
docker compose stop api celery pg_backup postgres
docker rm -f "$old_container" "$new_container" >/dev/null 2>&1 || true
[ -z "$(docker ps -q --filter "volume=$old")" ] || die "A container still uses ${old}."

# Leftovers of an upgrade that was killed.
if [ -e "$marker" ] && docker volume inspect "$new" >/dev/null 2>&1; then docker volume rm "$new"; fi
touch "$marker"
# With compose's labels, or every later start warns that the volume is not its own.
docker volume create --label "com.docker.compose.project=$project" \
    --label com.docker.compose.volume=postgres19 "$new" >/dev/null

start() { # container, volume, image, major
    docker run -d --name "$1" -v "$2:/var/lib/postgresql" -e "PGDATA=/var/lib/postgresql/$4/docker" \
        -e POSTGRES_USER="$user" -e POSTGRES_DB=postgres -e POSTGRES_HOST_AUTH_METHOD=scram-sha-256 \
        -e POSTGRES_PASSWORD="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" "$3" >/dev/null
    for _ in $(seq 60); do
        # Over TCP: while a new volume is set up, a temporary server answers on the socket.
        docker exec "$1" pg_isready -q -h 127.0.0.1 && return 0
        sleep 1
    done
    docker logs --tail 20 "$1" >&2
    die "PostgreSQL $4 did not start."
}
# "schema.table rows" for every table of every database.
count_rows() { # container
    docker exec "$1" psql -U "$user" -d postgres -v ON_ERROR_STOP=1 -Atc \
        "SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY 1" | while IFS= read -r db; do
        echo "[$db]"
        docker exec "$1" psql -U "$user" -d "$db" -v ON_ERROR_STOP=1 -Atc \
            "SELECT format('%I.%I ', schemaname, tablename) || (xpath('/row/c/text()', query_to_xml(
                 format('SELECT count(*) AS c FROM %I.%I', schemaname, tablename), false, true, '')))[1]::text
             FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema') ORDER BY 1" </dev/null
    done
}

say "Copying everything out of PostgreSQL 18, to ${dump_dir}"
start "$old_container" "$old" "$old_image" 18
(umask 077 && docker exec "$old_container" pg_dumpall -U "$user" | gzip >"$dump_dir/everything.sql.gz")
count_rows "$old_container" >"$dump_dir/rows-18.txt"
docker stop "$old_container" >/dev/null

say "Loading it into PostgreSQL 19"
start "$new_container" "$new" "$image" 19
# A new server already has its superuser. The dump's next line gives it its old password.
gunzip -c "$dump_dir/everything.sql.gz" |
    LC_ALL=C grep -avxF -e "CREATE ROLE ${user};" -e "CREATE ROLE \"${user}\";" |
    docker exec -i "$new_container" psql -U "$user" -d postgres -v ON_ERROR_STOP=1 -q >/dev/null

say "Comparing the rows of every table"
count_rows "$new_container" >"$dump_dir/rows-19.txt"
[ "$(grep -vc '^\[' "$dump_dir/rows-18.txt")" -gt 0 ] || die "No tables were found."
diff "$dump_dir/rows-18.txt" "$dump_dir/rows-19.txt" || die "Some tables do not have the same rows."
docker exec "$new_container" vacuumdb -q -U "$user" --all --analyze-only
docker stop "$new_container" >/dev/null
rm -f "$marker"
finished=true

cat <<EOF

PostgreSQL 19 is ready. The site is still stopped: start it as step 4 of
docs/postgresql-19-upgrade.md says.

  Copy of everything:   ${dump_dir}/everything.sql.gz (it holds password hashes)
  Old data, for going back: the ${old} volume
EOF
