# PostgreSQL 19 Upgrade

This stack runs PostgreSQL 19 on the Debian *bookworm* base. Stay on bookworm: the data's collation was created against glibc 2.36, and the trixie base (2.41) trips a collation-version mismatch that would force a REINDEX.

A new major version cannot open the previous one's data. Compose therefore mounts a new `archetype_postgres19` volume, and a script copies everything into it. The `archetype_postgres18` volume is only read and stays for going back. (`archetype` is the default project name; `docker compose config | grep ^name` shows yours.)

A new installation needs nothing from this page.

## What protects you

`scripts/deploy.sh`, and every `just` recipe that can start PostgreSQL, stop with a message until the copy is complete. A plain `docker compose up` or `docker compose run` is not checked. If one was run too early, the site looks empty, but your data is still in the old volume. Remove the new, empty one and carry on below:

```bash
docker compose down
docker volume rm archetype_postgres19
```

## Upgrading

The site is down from step 3 until step 4 is done, a few minutes on beta.

1. **Before you update this repository**
   - Remove any `POSTGRES_IMAGE` line from `.env`, so that the version follows the checkout.
   - Check free disk space: you need room for a second copy of the database and a compressed dump.
   - Run `just backup` and copy the dump off the server. (After the update this recipe refuses, but step 3 also makes a full dump before it changes anything.)
   - On beta, make sure that no deploy starts meanwhile: `systemctl stop archetype-poll.timer`, and check that no Deploy beta run is active. A deploy starts the timer again.
2. **Update this repository** to the version with PostgreSQL 19. On beta, merging does that; its deploy then stops at the check and the site keeps running on 18.
3. **Copy the data.** Over SSH, run this inside `tmux`. If another stack uses this PostgreSQL, stop it first. On beta that is the AI preview: `docker compose stop` in `/srv/archetype/preview`.

   ```bash
   just postgres-upgrade-18-to-19
   ```

   It stops `api`, `celery`, `pg_backup` and `postgres`, dumps every database with its roles and passwords, loads the dump into PostgreSQL 19, and compares the number of rows in every table. If anything fails, you press Ctrl-C or the connection drops, it removes the unfinished copy and starts PostgreSQL 18 again.

   The dump, in `backups/postgres-upgrade/<timestamp>/`, holds password hashes. Copy it off the server too, and keep it private.
4. **Start the site.** On beta, run the Deploy beta workflow by hand, then `docker compose up -d` in `/srv/archetype/preview`. Elsewhere:

   ```bash
   just up-bg
   docker compose restart nginx
   just migrate
   just collectstatic
   ```

5. **Check**: `just postgres-version` says 19, `docker compose ps` shows `pg_backup` running, you can sign in to the backoffice, and a search works. On beta, the AI preview answers too.

## Going back to 18

What was written since the upgrade stays behind in PostgreSQL 19; take a `just backup` first if you need it.

1. On beta, revert the merge and let it deploy. Elsewhere, check out the previous commit of this repository and start the site as in step 4.
2. Once the site runs on 18 again, remove the 19 volume: `docker volume rm archetype_postgres19`. Otherwise the next attempt would start on that outdated copy.

Remove `archetype_postgres18` only once PostgreSQL 19 has run well for a while.
