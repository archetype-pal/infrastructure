# infrastructure
This repository contains instructions for setting up the Archetype server on your machine.   
Following the instructions require a little bit of a technical background.

**For all instructions, you will require a terminal window open**

## Prerequisites 
- `Xcode Command Line Tools` Required only for mac
  - Open a terminal and run `xcode-select --install`
- `Git`: Install from https://git-scm.com/downloads
- `Docker`: Install from https://docs.docker.com/engine/install/
- `just`: Command runner used for the shortcuts below. Install from https://github.com/casey/just#installation (`brew install just`, `cargo install just`, or a prebuilt binary on Windows). You can also run the underlying `docker compose` commands directly if you'd rather not install it.


## Steps

1. Get a copy of the needed files from github:
    ```bash 
    >>> git clone git@github.com:archetype-pal/infrastructure.git

    # Navigate to the project directory
    >>> cd infrastructure
    ```

2. Adjust the project configuration to suit your needs.  
    Create a new file `env_file` and fill it with the required variables. A working example can be found [here](./env_file.example).

    Compose substitutes some values into `compose.yaml` itself, and it reads
    those from a second file, `.env`, never from `env_file`: `POSTGRES_DB`,
    `POSTGRES_USER`, `POSTGRES_PASSWORD`, `REDIS_PASSWORD`, `MEILI_ENV`,
    `BACKEND_IMAGE`, `FRONTEND_IMAGE`, `MEDIA_HOST_PATH`, `DRF_NUM_PROXIES` and
    the `SIPI_*` keys. Set them in `.env` as well (the Postgres ones must match
    `DATABASE_URL` in `env_file`), or Compose silently uses its defaults:
    `MEILI_ENV`, for one, defaults to `development`. The
    [beta deployment](./docs/beta-deployment.md#environment-keys) shows a
    working split between the two files.

    One frontend image serves every domain. Its public URLs follow `DOMAIN` in
    `env_file` (see [`frontend.env`](./frontend.env)) and are read when the
    container starts. Frontend images built before this have one domain baked in
    and ignore these settings.

    Existing deployments with PostgreSQL 18 data need a one-time database upgrade before starting the normal PostgreSQL 19 stack. Follow [the PostgreSQL 19 upgrade runbook](./docs/postgresql-19-upgrade.md) first (from PostgreSQL 17, first run [the PostgreSQL 18 upgrade](./docs/postgresql-18-upgrade.md) from the last commit whose `compose.yaml` has `postgres18`).

3. Point an `A record` for `DOMAIN` at your server, get a certificate, then run
    the project in the background
    ```bash
    >>> just certbot-first
    >>> just up-bg
    ```
    The default `nginx.conf` serves HTTPS only, and nginx will not start until
    a certificate for `DOMAIN` exists (see
    [TLS certificates](#tls-certificates) below). Behind a Cloudflare Tunnel,
    skip `certbot-first` and layer `compose.tunnel.yaml` on top instead: plain
    HTTP, no certificates.
    [docs/beta-deployment.md](./docs/beta-deployment.md) describes that setup.
4. Run the database migrations
    ```bash
    >>> just migrate
    ```
5. Create the first admin account. A new database has none.
    ```bash
    >>> docker compose exec api python manage.py createsuperuser
    ```
6. Collect the static files. Without them, API pages opened in a browser (the
   browsable API) return a 500.
    ```bash
    >>> just collectstatic
    ```
7. Build the search indexes (creates the Meilisearch schemas and loads documents from the DB)
    ```bash
    >>> just reindex
    ```
8. Open `https://<DOMAIN>` in your browser.

> Run `just` (or `just --list`) at any time to see every available command.

The `pg_backup` service dumps the database into `./backups/` once a day. See
[the backup runbook](./docs/backup-runbook.md) for restores, and for what the
dump does not cover.

## Upgrading an existing deployment

The steps above describe a first deployment. To move a running server to a new
release:

```bash
>>> just pull                    # fetch the new images
>>> just up-bg
>>> docker compose restart nginx # see below
>>> just migrate                 # always: a release may add tables or columns
>>> just collectstatic           # always: static files are not in the image
```

nginx looks up the `api` and `frontend` containers once, at startup. When
`up-bg` recreates them, nginx keeps proxying to the old addresses and returns
502 until it is restarted.

That is enough for most releases. **A release that adds or changes search
facets, filters or sort fields additionally needs:**

```bash
>>> just setup-search-indexes
```

Meilisearch applies index *settings* only when they are pushed, so new facets
stay invisible until this runs: the site keeps working, it simply returns no
values for them. Run `just reindex` instead if the shape of the indexed
documents changed too (it does `setup-search-indexes` then reloads every
document). Releases needing that extra step say so in their notes.


## Enable image uploads (backoffice)

Superusers can upload manuscript images from the backoffice, and carousel
images, partner logos and the site logo from the site-content screens. Both
write under `storage/` from the backend containers, which run as the image's
unprivileged `archetype` user, so the target directories need a one-time setup:

```bash
>>> just setup-upload-storage
```

It is safe to repeat, so run it on upgrades too. It prepares
`storage/uploads_tmp/`, `storage/media/uploads/`, `storage/media/carousel/`,
`storage/media/partners/` and `storage/media/branding/`. Without it the first
carousel, partner or logo upload fails with a server error, because the
container cannot create those directories under a host-owned `storage/media/`.

The converted JP2 is the only copy of an uploaded image. Uploads land under
`MEDIA_HOST_PATH` (default `storage/media/`) — see
[the backup runbook](./docs/backup-runbook.md) for why that variable decides
what your backup job has to cover.


## TLS certificates

The default stack needs a certificate for `DOMAIN` (set in `env_file`).
`nginx.conf` reads `certs/live/$DOMAIN/fullchain.pem` and `privkey.pem`, and
nginx does not start while they are missing.

Point an `A record` for the domain at your server, then get the first one:
```bash
>>> just certbot-first
```
It stops nginx if it is running and answers Let's Encrypt's challenge on port 80
itself; run `just up-bg` afterwards.

> Certificates expire after 90 days. Renew with `just certbot`, which goes
> through the running nginx, then `docker compose restart nginx`, or wire both
> into a cron job on the host.

## troubleshooting
Since this setup process is very delicate, it's important to know how to check the logs.  
Run the following command
```bash
>>> just logs
```
to see a real-time view of the logs across all services. `just ps` shows which
services are up.

## Acknowledgements

The DigiPal project runs on the [Archetype 3](https://archetype-pal.ink/) platform which was developed in collaboration between the University of Glasgow, and [AOROC](https://archeo.ens.fr/) at the [École Pratique des Hautes Études – Université PSL](https://www.ephe.psl.eu/) / [Biblissima+](https://projet.biblissima.fr) (Paris, France). Biblissima+ receives funding from the French state managed by the [Agence Nationale de Recherche](http://anr.fr/) under the Programme d’investissements d’avenir (France 2030), under grant no. ANR-21-ESRE-0005.

The DigiPal project (Archetype versions 1 and 2) was originally developed at the [Department of Digital Humanities](http://www.kcl.ac.uk/ddh) at King's College London and was funded by the [European Research Council](http://erc.europa.eu/) (ERC) as part of the European Union [Seventh Framework Programme (FP7)](http://cordis.europa.eu/fp7/home_en.html) under [grant agreement n° 263751](https://cordis.europa.eu/project/id/263751). The DigiPal project ran from 2010 to 2014. From 2014–2025, the site was hosted and maintained by the King's Department of Digital Humanities, then the King's Digital Lab under a Service Level Agreement.

## License

Licensed under the [GNU Affero General Public License v3.0](LICENSE).
