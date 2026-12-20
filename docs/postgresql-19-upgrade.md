# PostgreSQL 19 Upgrade

This stack runs PostgreSQL 19 on the Debian *bookworm* base (`POSTGRES_IMAGE`, default set in `compose.yaml`). Stay on bookworm: the data's collation was created against glibc 2.36, and the trixie base (2.41) trips a collation-version mismatch that would force a REINDEX.

A major version cannot start on an older major's data directory. Compose mounts a new `postgres19` volume at `/var/lib/postgresql` (`PGDATA=/var/lib/postgresql/19/docker`). The PostgreSQL 18 volume, `archetype_postgres18`, is left untouched, which is what makes rollback possible.

`scripts/deploy.sh` refuses to deploy while `archetype_postgres19` does not exist and an older Postgres volume does: starting the stack then would serve an empty database. The refusal changes nothing, so the running PostgreSQL 18 stack keeps serving until the upgrade has run.

## Fresh Server Setup

A new installation has no older volume and needs nothing from this page. `just postgres-version` should report PostgreSQL 19.x.

## Existing PostgreSQL 18 Deployment

Run this in one sitting. The site stays up through step 3 and is down from step 4 until step 5 finishes; on beta that is a few minutes.

1. **Pre-flight.**
   - Confirm the database name, user and password in `env_file`. The helper reads `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD` and `POSTGRES_IMAGE` from the shell or `env_file` (never `.env`) and exports them to every `docker compose` call it makes.
   - Remove any `POSTGRES_IMAGE` line from `.env` and `env_file`. The compose default then follows the checkout (18 before the merge, 19 after, and 18 again on rollback). A pin set to 18 would start PostgreSQL 18 on the upgraded data, and the helper would refuse to run. A pin set to 19 would start PostgreSQL 19 on the 18 data if anything recreated the container before the merge.
   - Check free disk space: the upgrade needs room for the dumps and a second copy of the database (`docker system df -v` shows the `archetype_postgres18` size).
2. **Back up** and copy the dump off the host:

   ```bash
   just backup
   ```

3. **Merge** the commit that moves compose to PostgreSQL 19 (on beta, merging pulls it onto the host). Every deploy now stops at the guard above and the PostgreSQL 18 stack keeps serving. Until step 4 has run, do not start anything else through compose, such as the beta-maintenance `reindex` task: its `docker compose run` could start PostgreSQL 19 on an empty volume.
4. **Upgrade.** If another stack uses this PostgreSQL, stop it first so that it writes nothing while its database is copied. On beta that is the AI preview: run `docker compose stop` in `/srv/archetype/preview`, and `docker compose up -d` there after step 5.

   ```bash
   just postgres-upgrade-18-to-19          # interactive
   ./scripts/upgrade-postgres-18-to-19.sh --yes
   ```

   The helper holds the deploy lock, stops `api`, `celery`, `pg_backup` and `postgres`, dumps every non-template database (except `postgres`) through a temporary PostgreSQL 18 container on the old volume, starts PostgreSQL 19 on the new volume, restores the dumps, runs `vacuumdb --all --analyze-in-stages`, and runs Django migrations unless `--skip-migrate` is passed. Dumps go to `backups/postgres-upgrade/<timestamp>/`; copy them off the host too. It refuses to run while a deploy is running or if the PostgreSQL 19 volume already holds data.

5. **Bring the stack back.** On beta, run the Deploy beta workflow by hand (`gh workflow run deploy-beta.yml -R archetype-pal/infrastructure`): it deploys the newest images. The poll timer marks images as seen even when the guard refuses them, so images published since step 3 would otherwise wait for the next publish. Elsewhere, redeploy the current pins:

   ```bash
   ./scripts/deploy.sh "$(grep ^BACKEND_IMAGE= .env | cut -d= -f2-)" "$(grep ^FRONTEND_IMAGE= .env | cut -d= -f2-)"
   ```

## Verification

```bash
just postgres-version
docker compose run --rm api python manage.py check
docker compose ps    # pg_backup is running again
```

Open the site, sign in to the backoffice and run a search. Rebuild search indexes only if search results drift: `just reindex`.

## Rollback

Never start PostgreSQL 18 on the PostgreSQL 19 volume. To go back, revert the merge on `main` (on beta, Deploy beta then redeploys on `postgres18`), or elsewhere check out the previous infrastructure commit and deploy. The PostgreSQL 18 volume still holds the data as it was before the upgrade. Writes made after the upgrade are lost unless restored from a PostgreSQL 19 dump.

Delete `archetype_postgres18` only once PostgreSQL 19 has run cleanly for a while.
