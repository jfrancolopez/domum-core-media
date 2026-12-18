# Aurral

A self-hosted music server with its own acquisition pipeline. Promoted out of
`experiments/` into the regular stack on **2026-12-18**, at the operator's
request, after running as an isolated experiment since 2026-11-24.

`ENABLE_AURRAL` defaults to **0**. Aurral reaches the internet, bundles
`yt-dlp`, and talks to `aurral.org` for its friends and hub features. Enabling
it is a decision, not a default.

## What promotion changed, and why each change is safe

| Dropped | Why it is safe to drop |
|---|---|
| The egress firewall (`firewall.sh`) | It blocked Aurral from the LAN, the tailnet, the host and the production Docker networks while allowing the internet. It protected the rest of the host **from** Aurral, and it never stopped Aurral sending what it can read to wherever it likes. The operator has decided Aurral is trusted. |
| `restart: "no"` | In the experiment this was load-bearing, not a preference: the firewall lived only in the running kernel ruleset, so after a reboot the policy was gone and the container had to be gone too. This is why Aurral did not return after the 2026-12-16 reboot, and why that was correct. With no policy to outlive, the reason is gone and it is now `unless-stopped`. |
| The nginx sidecar and the fixed-IP `aurral0` bridge | They existed to be the only thing that could reach Aurral's port and to overwrite `X-Forwarded-For`. Traefik does both, on `domum-proxy`, like every other service here. |

## What is kept, and must stay kept

* **`TRUST_PROXY`.** At 3.1.0, with this unset, Aurral trusts
  `X-Forwarded-For` from **any private address** — that is, from any LAN
  client. GHSA-94q7-rfcf-xq9g (high) let a spoofed XFF sign in as admin under
  local auto-login, and GHSA-4fgw-3fq7-w4mp let it reset the login rate limit.
  Both are **fixed** at >= 3.0.0; this residual trust is **not**. Naming the
  proxy is the only bound on it. Aurral's own port is never published, so
  nothing else can present the header.
* **`AURRAL_SAFE_MODE=true`.** Plugins are unsigned, never auto-updated, and run
  *as Aurral* with admin API access.
* **The cloudflared stub.** Share links open a **public** Cloudflare quick
  tunnel straight to the Aurral UI, bypassing Traefik, the LAN and the tailnet.
  `yt-dlp` and the hub features are allowed; publishing the UI to the internet
  is not. Confirmed with the operator 2026-12-18. Deleting
  `$AURRAL_CLOUDFLARED_STUB` is the only step needed to reverse this, and it
  should be a deliberate one.
* **The pinned digest, with auto-update off.** `>= 3.0.0` is required for the
  advisories above, and a floating tag cannot express a floor. Aurral shipped
  3.0.0 → 3.1.0 in four days; review each upgrade.
* **uid 61001, read-only rootfs, all capabilities dropped,
  `no-new-privileges`.** The entrypoint only switches user when started as
  root; started non-root it execs node directly, so nothing needs a capability.

## Where the data lives, and what is protected

The two halves are on **different filesystems**, which is a fact about this
host and decides how each is treated:

| | Path | Filesystem | Snapshots | Off-site |
|---|---|---|---|---|
| Config — users, playlists, sessions, the generated admin API key, integration credentials | `/srv/data/aurral/config` | btrfs (`/dev/sda1`, `subvol=@data`) | **yes** | **yes** |
| Music library, staging, exports | `/srv/media/aurral/*` | ordinary directory on the **root** filesystem | no | no |

The split is the operator's decision of 2026-12-18: the config is small and is
the only part that cannot be re-downloaded, so it goes to Hetzner; the music
library gets the same treatment as Plex, Jellyfin, Navidrome, Calibre-Web and
Kavita, which is local only.

`/srv/media` being off the btrfs tier is **pre-existing and applies to every
media app on this host**, not something promotion introduced. Nothing under
`/srv/media` has ever been snapshotted.

## Promotion (once, by the operator)

The old experiment data is at `/srv/data/experiments/aurral/config` and
`/srv/media/experiments/aurral/{library,staging,exports}`. Move it with:

```
cd /opt/domum-core-media/operator
sudo ./domum-media-aurral-promote.sh              # dry run
sudo ./domum-media-aurral-promote.sh --confirm
```

The script copies the config with `cp -a --reflink=auto` on btrfs, where that
costs almost nothing, and **keeps the original**. It moves the music with
`rename(2)` within one filesystem, which is atomic, instant and duplicates
nothing — a copy there would cost real space for every byte. **It deletes
nothing**; remove `/srv/data/experiments/aurral/config` yourself once you are
satisfied.

Stage 5 converts `/srv/data/aurral` to a btrfs subvolume. Until that runs, the
config has no snapshot and therefore no rollback — the same gap Immich had
until 2026-12-17.

## Verification

A running container is not a working application. This host has twice been
told otherwise: `immich_machine_learning` passed its own healthcheck for three
weeks while every request to it failed at DNS, and ImmichFrame reported healthy
while serving an empty slideshow. So:

```
docker ps --filter name=aurral
curl -s -o /dev/null -w '%{http_code}\n' https://aurral.<domain>/
```

and then **open it and check your playlists are there**.

## Rollback

Aurral is a normal service now, so the ordinary paths apply:

```
sudo domum-media config set ENABLE_AURRAL 0
sudo domum-media apply
```

That stops and removes the container and changes nothing else. The config
directory, its snapshots and the music library all remain.

## Tests

`tests/aurral-promotion-smoke.sh` (in CI, 12 sections) asserts against the
**rendered** compose configuration: the hardening, that no host port is
published, that the Traefik upstream port is 3001 — measured from the
experiment's own `nginx.conf`, not assumed — that `TRUST_PROXY` is non-empty,
that plugins are off, that the cloudflared stub is mounted read-only, that the
image is pinned by digest at or above 3.0.0, that every registry in the CLI
knows about the service, that the off-site scope carries the config and **not**
the library, that no live code still points at `experiments/aurral`, and that
the promotion script copies rather than moves the config and deletes nothing.
Section 12 is a mutation test: removing the `TRUST_PROXY` line must make
section 4 fail.
