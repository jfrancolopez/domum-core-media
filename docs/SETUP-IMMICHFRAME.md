# ImmichFrame

A read-only slideshow of a **selected** Immich album, served at
`https://frame.<domain>` through the existing Traefik instance. Private: no
public DNS record, no published host port.

## Compatibility — CLEARED 2026-12-17

**ImmichFrame v1.0.40.0 requires Immich v3.3.0 or newer. This host now runs
Immich 3.4.2, so the requirement is met.** Measured 2026-12-17, after the
five-stage v3 upgrade:

```
GET https://photos.ladomum.com/api/server/version
  -> 200 {"major":3,"minor":4,"patch":2,"prerelease":null,"featureLevel":2}
immich_server, immich_machine_learning, immich_postgres, immich_redis: all healthy
pg_extension: vchord 0.4.3, vector 0.8.1  (pgvecto.rs removed)
```

What this does NOT yet prove: the frame has not been started against v3.4.2.
The version requirement is satisfied; that the slideshow actually renders is a
claim only `doctor immichframe` and a look at the screen can make. Until then
this section says "unblocked", not "working".

### What it used to say, and why it is kept

Measured 2026-12-15, against Immich 2.7.5, the frame started and stayed healthy
while being useless:

```
GET https://photos.ladomum.com/api/server/version -> 200 {"major":2,"minor":7,"patch":5}
immichframe v1.0.40.0 startup log:
  crit: Could not determine Immich server version ... Could not deserialize the
        response body stream as ImmichFrame.Core.Api.ServerVersionResponseDto
  crit: One or more Immich servers are unreachable or unsupported ...
        The slideshow may not work
GET http://<frame>:8080/api/Asset -> 500
```

That is the shape worth remembering: **a healthy container serving nothing.**
The same shape hid a three-week machine-learning outage on this host, where
`immich_machine_learning` passed its own healthcheck while every request to it
failed at DNS. A healthcheck answers "is this process up", never "is it doing
its job". `doctor immichframe` exists because of this.

The downgrade path was considered and rejected, and the reasoning still stands
in case the version requirement ever bites again: every ImmichFrame release
through v1.0.38.0 is affected by GHSA-m92v-p4vc-5vh9, which forwarded the
Immich API key across cross-origin redirects. The fix landed in v1.0.39.0,
which requires Immich v3.2.0+. There was no release that was both current and
Immich-2.x-compatible. The frame reads a family photo library through an API
key; that is not a place to run a known key-leaking version.

## What it is given, and what it is not

| | |
|---|---|
| Immich originals on disk | **not mounted.** Every photo arrives over the HTTP API |
| Immich database | **no credential, no route.** `IMMICH_DB_*` is absent from its environment |
| Docker socket | not mounted |
| Host ports | none. Traefik on `:443` is the only way in |
| Root filesystem | `read_only: true`; `/tmp` and the ASP.NET key ring are tmpfs |
| User | `1000:1000` (the image's own `APP_UID`) |
| Networks | `domum-proxy` (so the Traefik docker provider sees it) and `domum-internal` (so it can reach `immich_server` without leaving the host). Nothing else |
| Admin UI | **does not exist.** See below |

## Configuration is a file, and that is a security decision

`IMMICHFRAME_CONFIG_SOURCE=file` makes `Settings.json` the single source of
truth and **disables the `/admin` UI outright**. Upstream documents that the
admin UI shows stored Immich API keys in plain text to any logged-in admin, and
that a fresh instance offers anonymous onboarding until someone sets a password.
File mode removes both: there is no UI to log into, no `immichframe.db`, and no
unprotected first-run window.

`Settings.json` is **rendered**, never tracked — it carries the API key — by
`render_immichframe_settings`, which `apply` calls. It lands at
`/etc/domum-core-media/secrets/immichframe/Settings.json`, mode `0640`,
owner `root:1000`, in a `0750` directory, and is mounted `:ro`.

The renderer **refuses** rather than warns:

| condition | behaviour |
|---|---|
| no album, person or tag selected | **refuses.** Upstream resolves an empty selection as THE WHOLE LIBRARY. Override: `IMMICHFRAME_ALLOW_WHOLE_LIBRARY=1`, which also warns |
| API key file missing or empty | refuses, and prints the least-privilege scope list |
| viewer authentication secret missing | **refuses.** Nothing else guards the photos. Override: `IMMICHFRAME_ALLOW_UNAUTHENTICATED=1` |
| an album id that is not a UUID | refuses, naming the value |
| a key upstream does not accept | refuses before writing. File mode aborts container startup on an unknown key |

`ShowArchived`, `ShowFavorites`, `ShowMemories`, `ShowOnThisDayMemories`,
`ShowBirthdayMemories` and `ShowVideos` are all written as `false` explicitly —
not left to upstream defaults, so a future default change cannot widen what the
frame shows.

## Off-box integrations: all disabled

| feature | key | value written |
|---|---|---|
| OpenWeatherMap | `WeatherApiKey` | `""` — upstream enables weather *by entering a key*, so empty is off |
| OpenWeatherMap icon CDN | `WeatherIconUrl` | `null` — the browser would otherwise fetch icons from `openweathermap.org` |
| Webhook (HTTP POST per slide) | `Webhook` | `null` |
| Web calendars (`.ics` fetch) | `Webcalendars` | `[]` |
| Photo location text | `ShowImageLocation` | `false` |

`tests/immichframe-settings-render-smoke.sh` §5c asserts every one of these.

## Health: a 200 is not evidence

Measured against v1.0.40.0: `/`, `/admin`, `/health`, `/healthz`,
`/api/health` **and an invented path** all return HTTP 200 with the
single-page-app shell. The container healthcheck therefore requires a JSON body
from a real controller, `/api/Config`, and the probe is pure bash over
`/dev/tcp` because the image ships no `curl`, `wget`, `nc`, `python` or
`busybox`.

`domum-media doctor immichframe` reports the two claims separately:

- **APP UP** — `/api/Config` returned JSON.
- **PHOTOS FLOWING** — `/api/Asset` returned an asset list, which requires the
  Immich API key to be valid, scoped and accepted.

It also reports whether `IMMICHFRAME_HOST` resolves to *this* host, which is
how the `status-media` DNS gap was found.

## Operator setup

1. **Immich API key.** In Immich → Account Settings → API Keys, create a key
   named `immichframe` with **only** these permissions:
   `album.read album.statistics asset.view asset.read asset.statistics
   face.read memory.read person.read person.statistics tag.read`.
   Never reuse an administrator key.

   ```
   sudo install -m 600 -o root -g root /dev/null /etc/domum-core-media/secrets/immichframe_api_key
   printf '%s' '<the key>' | sudo tee /etc/domum-core-media/secrets/immichframe_api_key >/dev/null
   ```

2. **Viewer authentication secret.**

   ```
   printf '%s' "$(openssl rand -base64 32)" | sudo tee /etc/domum-core-media/secrets/immichframe_auth_secret >/dev/null
   sudo chmod 600 /etc/domum-core-media/secrets/immichframe_auth_secret
   ```

   The frame is then opened as `https://frame.<domain>/?authsecret=<secret>`.

3. **Album.** Open the album in Immich; the UUID is the last path segment of
   `/albums/<uuid>`. Put it in `IMMICHFRAME_ALBUMS` in
   `/opt/domum-core-media/config/domum-media.conf`, set `ENABLE_IMMICHFRAME=1`.

4. **DNS.** `frame.<domain>` must resolve to **this** host on both paths.
   **Done — measured 2026-12-17.** The LAN resolver answers with a CNAME to
   `traefik-media.<domain>`, which resolves to this host's LAN address; the
   tailnet resolver answers with this host's tailnet address. Both are this
   machine. A public resolver has **no record**, which is correct and must stay
   that way: this application is not to be exposed to the internet.

   Re-check with `getent hosts frame.<domain>` from a LAN client and from a
   tailnet client, and compare against `ip -4 -br addr` on this host. Addresses
   are deliberately not written here; `tests/identifier-audit.py` rejects them.

5. **Apply.** `sudo domum-media apply` renders the configuration and starts the
   container. Then `sudo domum-media doctor immichframe`.

## Rollback

It is a new, stateless service. Disabling it changes nothing else:

```
# set ENABLE_IMMICHFRAME=0 in config/domum-media.conf
sudo domum-media compose stop immichframe
sudo domum-media compose rm -f immichframe
sudo rm -rf /etc/domum-core-media/secrets/immichframe
# and revoke the API key in Immich
```

No volume, no `/srv/data` path, no database. Nothing else references it, so
removing it cannot affect another service's route, state or backup.

## Backup and recovery

The frame has **no durable state**. What must survive a rebuild is the
configuration, and all three pieces are in the encrypted recovery pack via
`recovery_pack_secret_files`: `immichframe_api_key`,
`immichframe_auth_secret` and the rendered `Settings.json`. Losing all of them
costs one new Immich API key and one `apply`.

## Tests

- `tests/immichframe-settings-render-smoke.sh` — drives the renderer: every
  refusal, the permission model, the atomic write, and two mutations (removing
  the whole-library gate, and an unknown key).
- `tests/immichframe-compose-smoke.sh` — the container contract, and the health
  probe **executed** against a JSON body, an SPA shell and a closed port.
