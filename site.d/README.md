# Rules for this site only

nginx loads every `*.conf` file in this folder into the site's `server` block.
The folder is empty by default, and git ignores the `.conf` files: they belong to
one installation, not to Archetype.

`archetype-2.conf.example` keeps a site's old links working after it moves from
Archetype 2. Copy it to `archetype-2.conf`, adjust it, and run
`docker compose restart nginx`. Test a change first with
`docker compose exec nginx nginx -t`.
