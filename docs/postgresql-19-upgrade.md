# PostgreSQL 19 Upgrade

This stack runs PostgreSQL 19 on the Debian *bookworm* base (`POSTGRES_IMAGE`, default set in `compose.yaml`). Stay on bookworm: the data's collation was created against glibc 2.36, and the trixie base (2.41) trips a collation-version mismatch that would force a REINDEX.

A major version cannot start on an older major's data directory. Compose mounts a new `postgres19` volume at `/var/lib/postgresql` (`PGDATA=/var/lib/postgresql/19/docker`). The PostgreSQL 18 volume, `archetype_postgres18`, is left untouched, which is what makes rollback possible.

`scripts/deploy.sh` refuses to deploy while `archetype_postgres19` does not exist and an older Postgres volume does: starting the stack then would serve an empty database. The refusal changes nothing, so the running PostgreSQL 18 stack keeps serving until the upgrade has run.

## Fresh Server Setup

A new installation has no older volume and needs nothing from this page. `just postgres-version` should report PostgreSQL 19.x.

## Existing PostgreSQL 18 Deployment

Run this in a maintenance window. The site is down from the first step to the last; on beta that is a few minutes.

1. Confirm the database name, user and password in `env_file`. The helper reads `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD` and `POSTGRES_IMAGE` from the shell or `env_file` (never `.env`) and exports them to every `docker compose` call it makes. If `env_file` or `.env` sets `POSTGRES_IMAGE` to a PostgreSQL 18 image, change it to `postgres:19.0-bookworm` (or remove it): the helper takes it as the image to upgrade to and refuses an 18 image, and the deploy would otherwise start PostgreSQL 18 on the upgraded data.
2. Take a logical backup and copy it off the host:

   ```bash
   just backup
   ```

3. Update the checkout to the commit that moves compose to PostgreSQL 19 (on beta, merging it does this; the deploy then stops at the guard above).
4. Run the upgrade:

   ```bash
   just postgres-upgrade-18-to-19          # interactive
   ./scripts/upgrade-postgres-18-to-19.sh --yes
   ```

   The helper stops `api`, `celery` and `postgres`, dumps every non-template database (except `postgres`) through a temporary PostgreSQL 18 container on the old volume, starts PostgreSQL 19 on the new volume, restores the dumps, runs `vacuumdb --all --analyze-in-stages`, and runs Django migrations unless `--skip-migrate` is passed. Dumps go to `backups/postgres-upgrade/<timestamp>/`. It refuses to run if the PostgreSQL 19 volume already holds data.

5. Bring the stack back with the current image pins (on beta, rerun the deploy):

   ```bash
   ./scripts/deploy.sh "$(grep ^BACKEND_IMAGE= .env | cut -d= -f2-)" "$(grep ^FRONTEND_IMAGE= .env | cut -d= -f2-)"
   ```

## Verification

```bash
just postgres-version
docker compose run --rm api python manage.py check
```

Rebuild search indexes only if search results drift: `just reindex`.

## Rollback

Never start PostgreSQL 18 on the PostgreSQL 19 volume. To go back, check out the previous infrastructure commit (compose on `postgres18`) and deploy; the PostgreSQL 18 volume still holds the data as it was before the upgrade. Writes made after the upgrade are lost unless restored from a PostgreSQL 19 dump.

Delete `archetype_postgres18` only once PostgreSQL 19 has run cleanly for a while.
