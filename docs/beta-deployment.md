# Beta deployment (beta.archetype-pal.ink)

A single Hetzner CX33 (4 vCPU, 8 GB, Ubuntu) runs the full stack behind a
Cloudflare Tunnel. No web ports are open; SSH is the only inbound service.

| | |
|---|---|
| Host | `root@65.109.239.185` (key-only SSH) |
| Checkout | `/srv/archetype/infrastructure` |
| Media corpus | `/srv/archetype/media` (`MEDIA_HOST_PATH`), on its own Hetzner volume, `archetype-media`; its two mounts are in `/etc/fstab` |
| Tunnel | `archetype-beta`, credentials in `/srv/archetype/cloudflared/` |
| Compose files | `compose.yaml` + `compose.tunnel.yaml` + `compose.cloudflared.yaml`, selected by `COMPOSE_FILE` in `.env` |

Because `COMPOSE_FILE` lives in `.env`, plain `docker compose …` and every
`just` recipe on the host already use the tunnel overlays.

## How traffic flows

Cloudflare edge → `cloudflared` container (outbound tunnel) → `nginx:80` over
the compose network → api / frontend / SIPI. nginx publishes no host port:
Docker-published ports bypass ufw, so publishing one would expose the stack.

## Continuous deployment

New images reach the host without GitHub's help. A systemd timer on the host
(`host/archetype-poll.timer`, every three minutes) runs
`scripts/poll-images.sh`, which reads the digests behind `backend:latest` and
`frontend:beta` from ghcr.io with an anonymous pull token (the packages are
public) and, when one has changed since the last run, calls `scripts/deploy.sh`
with both pinned by digest. The last-seen digests live in
`/var/lib/archetype-poll/seen`, so a manual rollback to an older image stays
until the next image is published, and a bad image is tried once and rolled
back. Every deploy takes `/run/lock/archetype-deploy.lock`, so a timer run
never interleaves with a workflow run.

`.github/workflows/deploy-beta.yml` SSHes to the host and runs
`scripts/install-poll-timer.sh` (refreshes the timer units) and
`scripts/deploy.sh`:

- **push to main**: this repo's config changed; redeploy with the current images.
- **manual run**: optionally pass explicit images, which is also how to roll back.

On the host: `systemctl list-timers archetype-poll.timer` shows the next run,
`journalctl -u archetype-poll.service` the deploy output. The maintenance
workflow's `status` task prints both.

`deploy.sh` first checks that the database is there for this PostgreSQL version
([PostgreSQL 19 upgrade](./postgresql-19-upgrade.md)), then prunes unused images older than a day, pulls, restarts,
migrates, collects static, then smoke-tests through nginx with the public Host
header. If any step fails it restores the
previous pins in `.env` and restarts on them.

Secrets: `BETA_SSH_KEY` (a deploy-only key in root's `authorized_keys`) and
`BETA_KNOWN_HOSTS`; variable `BETA_HOST`.

`.github/workflows/beta-maintenance.yml` runs one fixed task on the host with
the same deploy key, for when no personal key can log in. Start it from the
Actions tab or `gh workflow run beta-maintenance.yml -f task=<task>`:

- `status`: container health, the Python version in api and celery, a Celery ping.
- `reindex`: `just reindex`, then `status`.

If image deploys stop, check the timer first (`status` task above); the
workflow has no schedule to disable.

`frontend:beta` and `frontend:latest` name the same image. The frontend reads its
public URLs when it starts, from `frontend.env`, which builds them from `DOMAIN`
in `env_file`. Images from before that change have them baked in and ignore it.

## Rebuilding the host from scratch

1. `ssh root@HOST 'bash -s' < scripts/bootstrap-host.sh`
2. Clone this repo to `/srv/archetype/infrastructure`.
3. `cloudflared tunnel create <name>` on a machine logged in to Cloudflare; copy
   the credentials JSON to `/srv/archetype/cloudflared/credentials.json` and
   `chown 65532:65532` it (the cloudflared image runs as that uid).
4. Write `env_file` and `.env` (see the keys below) with fresh secrets, and put
   back `site.d/*.conf` from your copy.
5. Copy media: `rsync -a --partial media/ root@HOST:/srv/archetype/media/`.
6. `docker compose up -d --wait postgres meilisearch redis`, then restore a
   custom-format (`pg_dump -Fc`) dump:
   `docker compose exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --role="$POSTGRES_USER"' < dump`.
   A `pg_backup` dump (`.sql.gz`) is plain SQL and goes through `psql`
   instead; see [the backup runbook](./backup-runbook.md#restore--full).
7. `docker compose up -d --wait`, then `just migrate`, `just collectstatic`,
   `just setup-upload-storage`, `just reindex`, and
   `scripts/install-poll-timer.sh` (the first workflow deploy also installs it).
8. `cloudflared tunnel route dns --overwrite-dns <name> beta.archetype-pal.ink`.
   The `cert.pem` from `cloudflared tunnel login` is scoped to the zone picked
   at login; one for another zone silently creates
   `beta.archetype-pal.ink.<that zone>` instead. Adding a proxied CNAME to
   `<tunnel id>.cfargotunnel.com` in the dashboard does the same job.

Gotchas found while building this host:

- `scripts/deploy.sh` runs `just migrate`, `just collectstatic` and
  `just setup-search-indexes` after every image bump. The last applies index
  settings only; a backend change to a document builder still needs
  `just reindex` once both `api` and `celery` run the new image (the backend's
  `docs/search-operations.md` says which).
- `docker compose run` (used by `just migrate`, `just reindex`, …) reads stdin.
  When driving the host with `ssh HOST 'bash -s' < script`, add `</dev/null` to
  each recipe call or the first one swallows the rest of the script.
- Postgres credentials, `MEILI_ENV` and `REDIS_PASSWORD` are compose
  interpolation variables, so they must be in `.env`, not only in `env_file`.
- The api reads `CELERY_BROKER_URL` and `CELERY_RESULT_BACKEND` from
  `env_file`; their defaults carry no Redis password, so set them there.
  `compose.yaml` sets `CACHE_URL` itself.
- nginx resolves the `api` and `frontend` upstreams once at startup. After any
  command that recreates those containers, restart nginx or it returns 502.
  `scripts/deploy.sh` does this itself.
- Restore a database whose migration history matches `main`. A dump from a
  database that ran unmerged branch migrations carries extra tables and NOT
  NULL columns without defaults: reads work, but inserts into those tables
  fail, image uploads included.
- `NEXT_PUBLIC_IIIF_UPSTREAM` is the bare origin, never `…/sipi`. The frontend
  keeps `/sipi` from the API's IIIF URLs when it builds `/iiif-proxy` paths, so
  a `/sipi` upstream doubles the segment and every manuscript image 404s. It is
  set in `frontend.env`.
- Django serves `/media` only with `DEBUG` on; nginx serves it from the media
  mount instead. Without that, the home-page carousel images 404.
- `SECURE_SSL_REDIRECT=False`: public traffic is always HTTPS at the edge, and
  the frontend's server-side calls to `http://api` must not be redirected.
- Django's throttles must see the visitor's IP, not a header the visitor wrote.
  nginx passes Cloudflare's `CF-Connecting-IP` as a one-entry
  `X-Forwarded-For`, and compose sets `DRF_NUM_PROXIES=1` to read it. Without
  that, DRF keys `LoginThrottle` on the whole header, and a forged value per
  attempt dodges the login rate limit.

## Environment keys

`.env`: `COMPOSE_FILE`, `BACKEND_IMAGE`, `FRONTEND_IMAGE`, `MEDIA_HOST_PATH`,
`POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`, `MEILI_ENV`,
`REDIS_PASSWORD`, `CLOUDFLARE_TUNNEL_ID`, `CLOUDFLARE_CREDENTIALS_FILE`, and
optionally `DRF_NUM_PROXIES` (defaults to 1), `WEB_CONCURRENCY` (API workers,
defaults to 2), `SIPI_MAX_WAITING` (picture requests that may wait, defaults to
400), `SIPI_QUEUE_TIMEOUT` (seconds each may wait, defaults to 30) and the
`SIPI_*` hardening keys.
Compose reads these only from here: its `environment:` values override
`env_file`, and SIPI gets no `env_file` at all.

`env_file`: everything in `env_file.example`, plus `CELERY_BROKER_URL` and
`CELERY_RESULT_BACKEND`. With `MEILI_ENV=production`, also set
`MEILISEARCH_API_KEY` to the value of `MEILI_MASTER_KEY`.

The AI programme's keys in `env_file.example` (`ML_*`, `ANTHROPIC_API_KEY`,
`DRF_THROTTLE_AGENT_RATE`, `AGENT_DEADLINE_SECONDS`, `LEARN_*`,
`DRF_THROTTLE_LEARN_RATE`) are read only by a build
of the AI programme branch (backend#202), which beta does not run. Leave
them out of beta's `env_file`, or at their defaults: both switches false, no
provider key. The glyph encoder service, `embedder`, and the reader, `htr`,
are in the `ml` compose profile, the tutor's worker, `celery_learn`, in the
`learn` profile, and the hourly clean-up, `learn_prune`, in both, so beta's
`up` neither builds nor starts them.
