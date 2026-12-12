# Snap!Cloud Deployment Guide

This guide covers production-only deployment concerns. For local
development setup see [`INSTALL.md`](./INSTALL.md).

nginx serves static error pages from `static/errors/`.

## Snap! checkouts on the server

The production server keeps several independent Snap! checkouts. They are
served from the locations defined in [`nginx.conf.d/snap-ide.conf`](../nginx.conf.d/snap-ide.conf):

| Path on disk            | Served at              | Tracks                                  |
| ----------------------- | ---------------------- | --------------------------------------- |
| `~/snapCloud/snap/`     | `/snap/`               | The latest tagged Snap! release         |
| `~/snap-versions/dev/`  | `/versions/dev/`       | `origin/dev` (development version)      |
| `~/snap-versions/previous/` | `/versions/previous/` | A symlink to `vXX/`, a fixed copy of the previous major version. Updated by hand (see below) |
| `~/snap-versions/vNN/`  | `/versions/vNN/`       | Fixed copies of older major versions. The current major is a symlink to `../snap` |

`bin/update-snap` refreshes the first two: it `git fetch`es each
checkout, switches to the right ref, and then runs `bin/compress`
against the checkout to produce `.gz` siblings of every text asset.
It does not touch `previous` or the `vNN` directories.

The dev checkout sits on a local `dev` branch that `bin/update-snap`
resets to `origin/dev`. To update it between releases, run
`git pull origin dev` in that directory (it fast-forwards), or run
`bin/update-snap`. Do not check out `master` there.

`bin/deploy` does the equivalent for `~/snapCloud/static/` itself.

### Updating `/versions/previous`

`/versions/previous` must be updated by hand after each new major
version of Snap!, so that it serves the latest patch of the previous
major version. This happens about once a year, so there is no script.

Below, `XX` is the major version that just became "previous" and `YY`
is the new one (for example `XX=12`, `YY=13`). Until now `vXX` was a
symlink to `../snap`.

1. Replace the `vXX` symlink with a clean copy of the last `XX` patch,
   taken from the GitHub release zip (not a git checkout):

   ```bash
   cd ~/snapCloud/snap-versions
   curl -L -o vXX.zip https://github.com/jmoenig/Snap/archive/refs/tags/vXX.Y.Z.zip
   unzip -q vXX.zip            # creates Snap-XX.Y.Z/
   rm vXX                      # the old symlink to ../snap
   mv Snap-XX.Y.Z vXX && rm vXX.zip
   ~/snapCloud/bin/compress vXX
   ```

2. Point the `previous` symlink at it:

   ```bash
   ln -sfn vXX/ previous
   ```

3. Create a `vYY` symlink to the current release checkout:

   ```bash
   ln -s ../snap vYY
   ```

4. Update the version number on the versions page
   ([`views/static/versions.etlua`](../views/static/versions.etlua)):
   the "current version" sentence and the upper bound of the list, then
   deploy.

Check `https://snap.berkeley.edu/versions/previous/`,
`/versions/vXX/` and `/versions/vYY/` afterwards.

## gzip configuration

Gzip is configured **once**, at the `http { }` level in
[`nginx.conf`](../nginx.conf):

```nginx
gzip on;              # on-the-fly compression for dynamic responses
gzip_static on;       # serve a precompressed .gz sibling when present
gzip_min_length 1000; # don't bother for tiny responses
gzip_proxied any;
gzip_vary on;
gzip_comp_level 6;
gzip_types *;
```

Because these directives live at the http level, every server / location
inherits them — including:

- `/snap/` and `/versions/` — Snap! checkouts, pre-compressed by
  `bin/compress`. `gzip_static` serves the `.gz` directly.
- `/static/` — Snap!Cloud's own CSS/JS/SVG, pre-compressed by
  `bin/compress` during `bin/deploy`.
- `/api/v1/` and `@lapisapp` — lapis dynamic responses (JSON, HTML).
  No `.gz` exists, so `gzip on` compresses them on the fly. This
  covers the large JSON payloads (project listings etc.) that can
  exceed 1 MB.
- `/`, `/old_site`, `/js-extensions` — any other static aliases.

### What is NOT pre-compressed

`bin/compress` deliberately skips `.html` files and `sw.js`. The
`/snap/` and `/versions/` locations use `sub_filter <head> $cloud_loc;`
to inject a `<meta name="snap-cloud-domain">` tag at runtime, and
`gzip_static` would serve the .gz before `sub_filter` could touch the
response — silently dropping the substitution. nginx still gzips these
files dynamically via `gzip on`.

### `gzip_static` requirements

`gzip_static` requires the `ngx_http_gzip_static_module`. OpenResty —
which is what `bin/prereqs.sh` installs — ships with it enabled. If you
build nginx from source, pass `--with-http_gzip_static_module`.

## When pre-compression runs

| Trigger             | Compresses                                       |
| ------------------- | ------------------------------------------------ |
| `bin/update-snap`   | `~/snapCloud/snap/` and `~/snap-versions/dev/`   |
| `bin/deploy`        | `~/snapCloud/static/`                            |
| git hook (see next) | the checkout the hook is installed in           |

`bin/compress` is idempotent — it only re-gzips a file whose source is
newer than the existing `.gz`. Re-running it costs ~nothing.
It also removes any `.gz` whose source file is gone, so files deleted
or renamed upstream stop being served.

## Git hooks for automatic compression

`bin/update-snap` already pre-compresses each Snap! checkout when it
runs. For deployments that pull Snap! changes outside of `update-snap`
(e.g. a `git pull` you run by hand, or a webhook-driven update),
install a `post-merge` / `post-checkout` hook in each Snap! checkout
so compression always stays in sync with the source files.

### Installing the hook

Run the following **once per checkout** on the server:

```bash
for repo in \
    ~/snapCloud/snap \
    ~/snap-versions/dev; do
    hook="$repo/.git/hooks/post-merge"
    cat > "$hook" <<'EOF'
#!/usr/bin/env bash
# Re-build .gz siblings whenever the working tree changes.
set -e
"$HOME/snapCloud/bin/compress" "$(git rev-parse --show-toplevel)"
EOF
    chmod +x "$hook"
    # `git checkout` (used by update-snap and manual switches) fires
    # post-checkout, not post-merge — symlink the two so both trigger.
    ln -sf post-merge "$repo/.git/hooks/post-checkout"
done
```

Notes:

- The hook body is identical for every checkout, so it's safe to copy
  and to re-install if any checkout gets reset.
- `bin/compress` is idempotent, so leaving the hook installed costs
  nothing.
- The `post-checkout` symlink covers `bin/update-snap`, which uses
  `git checkout <ref>` rather than `git merge`. If your workflow also
  uses `git rebase`, add a `post-rewrite` symlink the same way.
- `*.gz` is in the Snap! repo's `.gitignore`, so the generated files
  never show up in `git status`.

### A matching hook for snapCloud itself

If you want `~/snapCloud/static/` to recompress whenever snapCloud
itself updates (rather than only on `bin/deploy`), install the same
hook in `~/snapCloud/`:

```bash
hook=~/snapCloud/.git/hooks/post-merge
cat > "$hook" <<'EOF'
#!/usr/bin/env bash
set -e
"$HOME/snapCloud/bin/compress" "$HOME/snapCloud/static"
EOF
chmod +x "$hook"
ln -sf post-merge ~/snapCloud/.git/hooks/post-checkout
```

### Alternative: `post-receive` for push-to-deploy setups

If a checkout receives pushes directly (i.e. it has its own bare repo
upstream on the server), install a `post-receive` hook on the bare
repo's side instead. It needs to find the work tree for the checkout:

```bash
#!/usr/bin/env bash
set -e
"$HOME/snapCloud/bin/compress" /path/to/checkout
```

Save as `<bare-repo>/hooks/post-receive` and `chmod +x` it.

## Verifying compression is live

After a deploy, sanity-check that nginx is actually serving the
pre-compressed bytes:

```bash
curl -sI -H 'Accept-Encoding: gzip' https://snap.berkeley.edu/snap/src/morphic.js \
    | grep -i 'content-encoding\|content-length'
```

You should see `content-encoding: gzip` and a `content-length` close to
the on-disk size of `src/morphic.js.gz` (much smaller than the
uncompressed `.js`). If the length matches the uncompressed source,
`gzip_static` did not find the `.gz` — re-run `bin/update-snap` (for a
Snap! checkout) or `bin/compress ~/snapCloud/static` (for snapCloud)
to regenerate.

For lapis API responses, expect `content-encoding: gzip` but no
`content-length` (responses are chunked):

```bash
curl -sI -H 'Accept-Encoding: gzip' https://snap.berkeley.edu/api/v1/projects \
    | grep -i 'content-encoding\|transfer-encoding'
```

## Database connections

Lapis opens one [pgmoon](https://github.com/leafo/pgmoon) connection per
request and hands it back to OpenResty's cosocket keepalive pool when the
request finishes, so idle connections are reused by later requests on the
same nginx worker. On its own that pool has no upper bound: under load every
in-flight request opens its own connection, and with
`num_workers * worker_connections` requests possible at once the Snap!Cloud
can exhaust Postgres' `max_connections` (100 by default).

`config.lua` therefore sets two pgmoon options that OpenResty enforces per
worker:

- `pool_size` — a hard cap on open connections (busy + idle) from one worker
  to the same host/port/database/user.
- `backlog` — how many requests may wait for a connection once the cap is
  reached. Queued requests resume as soon as a connection is released.

Both are listed under pgmoon's
[`new(options)`](https://github.com/leafo/pgmoon#newoptions) and passed
through to OpenResty, whose
[`tcpsock:connect`](https://github.com/openresty/lua-nginx-module#tcpsockconnect)
docs define the exact behaviour. Lapis passes the whole `postgres` config table
to pgmoon
([`lapis/db/postgres.moon`](https://github.com/leafo/lapis/blob/master/lapis/db/postgres.moon)).
Postgres itself only has
[`max_connections`](https://www.postgresql.org/docs/current/runtime-config-connection.html).

The total number of server connections the Snap!Cloud can hold is
`num_workers * pool_size`. `pool_size` is derived from the database's
capacity:

```
pool_size = floor((DATABASE_MAX_CONNECTIONS - 20) / num_workers)
```

The 20 are left free for `psql`, `pg_dump`, migrations, and the superuser.
`backlog` is four times `pool_size`.

### Environment variables

All optional. They are read by `config.lua`, and must be declared in `.env`
and `nginx.conf`.

| Variable                   | Purpose                                                      |
| -------------------------- | ------------------------------------------------------------ |
| `DATABASE_MAX_CONNECTIONS` | Postgres `max_connections`, or pgbouncer's `max_client_conn` |
| `DATABASE_POOL_SIZE`       | Per-worker cap; skips the calculation entirely               |

Check the server's actual limit before tuning:

```sql
show max_connections;
```

### What happens when the pool is full

- Requests wait in the backlog until a connection frees up. They give up
  after the cosocket connect timeout (60s unless `lua_socket_connect_timeout`
  is set in `nginx.conf`) with a `postgres (default) failed to connect:
  timeout` error.
- Once the backlog is also full, requests fail immediately with
  `too many waiting connect operations`. Both surface as a 500 and land in
  Sentry, so a spike of them means the database is the bottleneck.
- Idle connections are closed after `lua_socket_keepalive_timeout` (60s by
  default), so a quiet server drops back towards zero connections.

### Monitoring

Connections identify themselves as `snapcloud` via `application_name`:

```sql
select state, count(*)
from pg_stat_activity
where application_name = 'snapcloud'
group by state;
```

The count should never exceed `num_workers * pool_size`. Sustained
`active` rows near the cap, or connect timeouts in the logs, mean the
database needs more capacity (raise `max_connections`, or put pgbouncer in
front of it and raise `DATABASE_MAX_CONNECTIONS` to its `max_client_conn`).

### Caveat

The pool lives inside the Lua VM, so it needs `lua_code_cache on`. Production
and staging already have it. Development defaults to off, which rebuilds the
VM (and drops the pool) on every request. Run with `CODE_CACHE=on` to test
pooling locally, e.g. `CODE_CACHE=on DATABASE_POOL_SIZE=2 lapis server` and
then fire more than two concurrent requests.

## Maintenance mode

```
bin/maintenance-mode on     # read-only
bin/maintenance-mode down   # everything returns 503
bin/maintenance-mode off
```

The script sets `MAINTENANCE_MODE` in `.env`, makes the
database read-only (`ALTER DATABASE … SET default_transaction_read_only`) or writable again, and
restarts the app. The app reads the mode once, at start (see `maintenance.lua`).

- **Read-only (`on`)**: site pages, the editor and GET API requests work, and logged-in users stay
  logged in (session tracking is paused). POST/PUT/DELETE requests get a 503 with a message the editor
  shows. Any other write (e.g. a GET route that updates a row) is refused by the database, and the app
  shows the same message instead of a 500. Site pages show a banner.
- **Down**: every app request gets a 503. Static files (including the editor at `/snap/`) still load.
- `off` unlocks the database before restarting, so the app never runs writable against a locked DB.

## Updating OpenResty

OpenResty comes from its apt repository (added by `bin/prereqs.sh`), so it is
not pinned in this repo. To update a server, staging first:

```bash
sudo bin/update-openresty
```

It upgrades `openresty` and its bundled libraries (`openresty-openssl3`,
`-pcre2`, `-zlib`; the package only requires minimum versions of these, so
apt would otherwise leave them old), tests the last compiled
`nginx.conf.compiled` with the new binary (`openresty -t`), and restarts
`snapcloud_daemon`. A restart is needed: a reload keeps the old binary and
libraries loaded. It also restarts when nothing is left to upgrade but nginx
still has a replaced binary or library loaded. If the config test fails it stops before restarting, so the old
version keeps serving; fix the config and run the script again, and it picks
up at the test. Afterwards, check the version:

```bash
curl -sI https://snap.berkeley.edu/ | grep -i ^server   # server: openresty/1.31.9.1
```

### HTTP/2 (NGINX2Shell)

HTTP/2 is switched on in `nginx.conf` (`http2 on;`, the only `http2` setting).
It needs OpenResty 1.31.9.1 or later: older versions have the "NGINX2Shell"
bugs, CVE-2026-123007 and CVE-2026-123633, fixed in nginx 1.31.9 / 1.30.7. If
a server can't be upgraded, set `http2 off;` and deploy. Don't add `http2` to
a `listen` line or a server block: it turns HTTP/2 on for every host on port
443, whatever `nginx.conf` says. To check:

```bash
curl -s -o /dev/null -w '%{http_version}\n' --http2 https://snap.berkeley.edu/   # 2 when on, 1.1 when off
```

### TLS settings

The TLS settings for every host are in `nginx.conf.d/ssl-shared.conf`. The
cryptography itself comes from the OpenSSL that OpenResty bundles
(`openresty-openssl3`), so `bin/update-openresty` is also how TLS gets
security fixes and new algorithms.

**Post-quantum.** `ssl_ecdh_curve` lists the key exchange groups, in order of
preference:

| Group | What it is |
| --- | --- |
| `X25519MLKEM768` | Post-quantum hybrid: X25519 + ML-KEM-768 (FIPS 203). TLS 1.3 only. Chrome, Firefox, Safari and Edge send it by default. |
| `X25519`, `prime256v1`, `secp384r1` | Classical elliptic curves, for clients without ML-KEM and for TLS 1.2. |

A client that supports the hybrid gets it; everyone else connects as before.
This protects recorded traffic from being decrypted later by a quantum
computer ("harvest now, decrypt later"). It needs OpenSSL 3.5 or later on the
server: with an older library nginx fails to start
(`SSL_CTX_set1_curves_list("X25519MLKEM768:…") failed`). Production and
staging run OpenSSL 3.5; `bin/update-openresty` tests the config before it
restarts, so it would catch this.

What is *not* post-quantum:

- **Certificates.** Ours are RSA from Let's Encrypt. No public CA issues
  post-quantum (ML-DSA) certificates yet, and browsers don't accept them, so
  there is nothing to switch to. A quantum computer could impersonate the
  site at that future time, but can't decrypt today's traffic.
- **TLS 1.2 connections**, and the `DHE-*` ciphers and `certs/dhparam.cert`,
  which only TLS 1.2 clients without elliptic curves use.

To see what a server negotiates, use
[SSL Labs](https://www.ssllabs.com/ssltest/analyze.html?d=snap.berkeley.edu),
or in Chrome, DevTools > Privacy and security shows the key exchange of the
current connection. From a shell with OpenSSL 3.5+ (on the servers,
`/usr/local/openresty/openssl3/bin/openssl`):

```bash
openssl s_client -connect snap.berkeley.edu:443 </dev/null 2>/dev/null | grep 'Negotiated TLS1.3 group'
# Negotiated TLS1.3 group: X25519MLKEM768
```

When changing `ssl-shared.conf`, start from Mozilla's
[SSL Configuration Generator](https://ssl-config.mozilla.org/#server=nginx&config=intermediate)
("intermediate"), and deploy to staging first.

### New release alerts

[`.github/workflows/openresty-version.yml`](../.github/workflows/openresty-version.yml)
runs every Monday. It compares the `Server: openresty/…` header from
production and staging with the newest stable tag of
[openresty/openresty](https://github.com/openresty/openresty/tags), and opens
an issue "Update OpenResty to x.y.z.w" with links to the release notes if a
server is behind. Run it from the Actions tab to check now. It fails if the
header stops including a version (e.g. `server_tokens off`).

Watching **Releases** on the openresty/openresty GitHub repo does not work:
OpenResty pushes tags but often doesn't publish GitHub Releases. For a
personal alert, subscribe to the tags feed
(`https://github.com/openresty/openresty/tags.atom`) in a feed reader, or to
the announcements on [openresty.org](https://openresty.org/en/) /
the [forum](https://forum.openresty.us/).
