# Project status — the one authoritative summary

**What this file is for.** One place that answers *what is deployed, what is
merged but not deployed, what is blocked and on what kind of blocker, and what
comes next*. Everything else is detail: `backlog/QUEUE.md` holds the per-item
record, `docs/DEPLOYMENT-PLAN.md` holds the deployment measurements, `CLAUDE.md`
holds the durable rules.

**Every figure here carries the date it was measured, and the command that
re-derives it.** A running tally written into prose rots -- this project has
corrected the same stale count three times -- so nothing below should be
repeated to the operator without re-running the check beside it.

Last reconciled: **2026-12-15**, after a full review of the live host. The
figures in section 1 were re-measured that day; section 2z records what that
review found and what it changed. The previous reconciliation note, kept
because sections 2a and 2b were written under it: *2026-11-20, after
`a598abd` was deployed on 2026-11-19 and closed the reporting regression
recorded in section 2a; reporting verification and one received test email
recorded in section 2b.*

```
git rev-parse origin/main                      # what "current" means today
git -C /opt/domum-core-media rev-parse HEAD     # what production runs
git rev-list --count $(git -C /opt/domum-core-media rev-parse HEAD)..origin/main
```

---

## 1. Position

| | value | measured |
|---|---|---|
| `origin/main` | `c015b25` (plus this commit) | 2026-12-17 |
| production checkout | **`c015b25`** -- fast-forwarded by the operator on 2026-12-16 from `f31d583`, clean working tree, verified by reading `.git/refs/heads/main` directly. **Behind `main` again** as of this commit: the stage 4 archive fix below is undeployed | 2026-12-17 |
| installed binaries | `domum-media` **`cb9bc3dd237a`**, `domum-media-backup` `495f7a039802`, `domum-media-report` `14a5f7334adf` -- each verified by the deploy script against the `c015b25` checkout. The `c015b25` deploy reported `bin/domum-media` unchanged, correctly: that commit touched only `operator/` and `tests/` | 2026-12-17 |
| CI on `main` | green on `a362858`, `f512d19` (runs 49704412760, 49704794509). `1656ec6` failed on a FLAKY fixture, not on the code: the ImmichFrame probe test chose its port with `RANDOM` and collided, reporting the collision as "the probe REJECTED a real JSON body". Fixed in `f0f7e92`; the kernel now assigns the port | 2026-12-16 |
| open pull requests | none | 2026-12-15 |
| development worktrees | one: the primary checkout, on `main` | 2026-12-15 |
| host kernel | **6.12.121+deb13-amd64 running**; `/var/run/reboot-required` is gone. Rebooted by the operator 2026-12-16 16:13 EST; no failed units afterwards | 2026-12-16 |
| Immich | **v2.7.5 application on a VectorChord database** -- mid-upgrade, stages 1--3 of 5 done. `/api/server/version` answers `{"major":2,"minor":7,"patch":5}`; `pg_extension` lists `vchord 0.4.3` and `vector 0.8.1` and **no `vectors`**. This is a SUPPORTED pairing, not a broken one -- it is what the dual image exists for -- and it is safe to sit in. See the Immich section below | 2026-12-17 |
| containers | **13 running** 2026-12-17: the 12 from after the reboot plus `immichframe`. The two Aurral experiment containers are still `Exited (0)` from the 2026-12-16 reboot and were correct not to return -- they carried no restart policy because their firewall did not survive a boot. Aurral has since been promoted out of `experiments/` and will run as `aurral`, with `unless-stopped`, once the operator runs the promotion. No privileged container, no added capability | 2026-12-17 |
| certificates | nine routes at **68--87 days**, every one `Verify return code: 0 (ok)` against the live listener with `-verify_hostname`. `frame.ladomum.com` correctly serves Traefik's DEFAULT certificate -- no router exists for it yet | 2026-12-15 |
| last backup | `domum-media-backup.service` exited **0/SUCCESS** 2026-12-15 02:41; `/var/log/domum-media/last-success` agrees. Single restic target, `cloud`, SFTP to Hetzner. **Exit 0 is not recoverability** -- see section 2z | 2026-12-15 |
| systemd | **no failed units**; `domum-media-image-refresh.timer` correctly `disabled` | 2026-12-15 |
| storage | btrfs `/srv/data` 932 G with **697 G free**; `/` 452 G with 354 G free. The 1 G drop is the 785 MB archived v2.7.5 server image; the subvolume conversion itself cost almost nothing, being a reflink copy. Last scrub 2026-12-06, next 2027-01-03 | 2026-12-17 |

---

## 2. DEPLOYED and working

Measured read-only on 2026-11-18. No unit is in the failed state and every
domum service's last run exited 0.

| | state |
|---|---|
| containers | 11 of 11 up; every service with a healthcheck is healthy |
| nightly backup | ran 02:31, heartbeat 10 h old at the time of measurement |
| weekly repository check + retention | ran Sun 2026-11-15, exit 0 |
| snapshot prune | ran Sun 2026-11-15 |
| host update check | ran Mon 2026-11-16 |
| five migrated services | real Btrfs subvolumes with retained proof snapshots |
| Btrfs scrub timer | installed and **enabled** by the operator 2026-11-03; next firing Sun 2026-12-06; no scrub has run from it |
| image-refresh timer | `disabled`, `inactive` -- as required |
| weekly report + alert unit | installed text verified 2026-11-20: `-report --write`, then `-report weekly --email --scheduled`, then unprefixed `health-notify --unless-reported`; `TimeoutStartSec=10m`. Timer `enabled, active`, `Persistent=true`, next firing **Sun 2026-11-22 08:10:55 EST**. `report weekly --stdout` renders in production (operator, 2026-11-19). |
| power sampling | code deployed with `a598abd` and **inert**: `domum-media-power-sample.timer` is not installed, and it is operator-only (absent from `auto-enable.timers`) |
| backup-freshness reader | an empty or whitespace-only heartbeat now answers *cannot tell* (rc=1) instead of fabricating *today 00:00* -- driven against the installed binary with `DOMUM_LOG_DIR` redirected |
| selective-backup surface | all eleven `capabilities --has` tokens answer **0**; they answered **2** (token unknown) before the deployment |
| protected tier | `/srv/data` 24 % used |

---

## 2z. What the 2026-12-15 review found

A full review of the live host: architecture, security posture, code, backups,
monitoring, and the new ImmichFrame application. Everything below was measured
that day on the running system, not read from this repository.

### What held up

Most of it. The things that are easy to get wrong here are right:

* **Container hardening.** All 14 running containers have
  `no-new-privileges:true`; none is privileged; none adds a capability.
* **The docker socket.** `docker-socket-proxy` has `POST=0`, every `ALLOW_*`
  at 0, the socket mounted `:ro`, `read_only: true`, and sits on an
  `internal: true` network holding exactly itself and Traefik. Traefik's
  docker provider is pinned to that network. This is the single most
  dangerous object on a Docker host and it is properly locked down.
* **No public exposure.** Public DNS has no A record for the zone or for the
  wildcard; the zone's nameservers are Cloudflare's. Only Traefik's 80/443
  are published on `0.0.0.0`, and Aurral's proxy is bound to two specific
  addresses rather than to all of them.
* **No drift.** The three installed binaries are byte-identical to both
  checkouts.
* **TLS.** Nine routes, all trusted, 68--87 days remaining.
* **Timers.** No failed units, and `domum-media-image-refresh.timer` is
  correctly disabled -- the gate that stops images moving on their own.

### What was wrong, and is now fixed

| | |
|---|---|
| Nothing read a certificate | `checkup_certificates` (`1656ec6`). Trust, Traefik's DEFAULT certificate, days remaining, and whether a renewal window was already missed. `checkup_container_dns` was a proxy for this -- stale DNS once blocked issuance -- and a cause is not a measurement |
| A healthy ImmichFrame container would have meant nothing | `checkup_immichframe` (`be6e3e6`). The healthcheck asks `/api/Config`, so the frame can be `healthy` with an empty slideshow; `/api/Asset` is now asked separately, and `[]` is not photos |
| The Aurral validator diagnosed a permission error as a quoting error | `f512d19`. Missing and unreadable are distinguished before the quoting hypothesis is reached |
| A flaky test accused the code of the fixture's fault | `f0f7e92`. The kernel assigns the fixture's port now |
| Two rotated logs were 0644 while the config said they must not be | `1656ec6`. `logrotate`'s `create 0640` sets the mode of the file it CREATES and never touches copies already rotated, so the config's claim that "rotation is the point at which permissions are corrected" did not reach them. `converge_local_installation` corrects them where root already is |
| This file and the queue both named a stale production revision | Corrected to the measured `07196f4`, with the command that produced it |

### What is NOT verified, and must not be read as healthy

The account running the review is in `docker` and `sudo` but **not** in `adm`
or `systemd-journal`, and `sudo` requires a password with zero `NOPASSWD`
entries. That is the correct posture and it is also a real limit on what one
unprivileged session can prove:

* **SMART is UNVERIFIED.** `smartctl` is installed at `/usr/sbin/smartctl`;
  `smartctl -H` returns Permission denied. The last recorded reading is
  2026-10-21 with all error counters at zero.
* **The backup log is unreadable** (0640 root). The service's exit status and
  `last-success` are both fresh, and neither is evidence of recoverability.
* **Aurral's isolation is GONE, on purpose (2026-12-18).** It is no longer an
  experiment: `compose/media/aurral.yml` behind `ENABLE_AURRAL`, routed through
  Traefik, `restart: unless-stopped`. The egress firewall, the nginx sidecar,
  the fixed-IP `aurral0` bridge and the file-based Traefik router are all
  deleted. The operator decided Aurral is trusted after a month of use; the
  policy only ever protected the host **from** Aurral, and never stopped Aurral
  sending what it can read wherever it likes. What is kept is the part that is
  still load-bearing at 3.1.0 -- `TRUST_PROXY`, `AURRAL_SAFE_MODE`, the
  cloudflared stub, the pinned digest, uid 61001, read-only rootfs, every
  capability dropped. See `docs/SETUP-AURRAL.md`.
* **`report weekly --dry-run` could not be run** -- it requires root, so no
  email preview was rendered this session. The report's inputs were audited by
  reading what each `checkup_*` function measures.
* **Restore has never been rehearsed from an off-host decryption.** This host
  holds only the age PUBLIC key, so it cannot decrypt what it writes. Every
  recovery pack is proven *intact*; none is proven *recoverable*. This is the
  single largest residual risk and it is unchanged by this session.

### Machine learning never ran, because the hostname did not exist (2026-12-16)

The 2026-12-15 review recorded that `smart_search`, `face_search`, `person` and
`asset_face` were all **0 rows** against 26,388 assets and could not say why.
The cause is now measured, and it is one line of configuration.

Immich defaults its model-server URL to UPSTREAM's service name, which uses
hyphens. Read out of the images themselves rather than from documentation --
`server/dist/config.js` in the running v2.7.5 image, and
`server/dist/dtos/config.dto.js` in the v3.4.2 image -- both say:

    urls: [process.env.IMMICH_MACHINE_LEARNING_URL
           || 'http://immich-machine-learning:3003']

This deployment names every container with UNDERSCORES. So, from inside
`immich_server`, `immich-machine-learning` is **NO SUCH HOST** while
`immich_machine_learning` resolves. Three independent measurements agree:

* the server's own log -- `Machine learning request to
  "http://immich-machine-learning:3003" failed: fetch failed`, then
  `Machine learning server became unhealthy`;
* BullMQ's `:id` counters in Redis -- **26,272** `smartSearch` and **26,272**
  `faceDetection` jobs enqueued, queues now empty, nothing paused;
* the machine-learning container's **entire log** from 2026-11-25 to
  2026-12-16: **22 lines of startup and not one request**.

The fix is `IMMICH_MACHINE_LEARNING_URL: http://immich_machine_learning:3003`
on `immich_server`, set explicitly exactly as `DB_HOSTNAME` and
`REDIS_HOSTNAME` beside it already are. The only cross-service reference that
had been left to a default was the only one that was wrong.
`tests/immich-ml-url-contract-smoke.sh` asserts the URL's host equals
`immich_machine_learning`'s `container_name`, so renaming either side fails.

**The monitoring finding matters more than the fix.** For three weeks every
container reported healthy and nothing was wrong anywhere an operator would
look. `immich_machine_learning` passes its own healthcheck while serving
nobody, and the server treats an unreachable model server as a per-job warning.
A healthy container is not a reached container, and no check in this repository
asks whether a dependency is actually being used.

It is **repository-only**. Applying it recreates `immich_server`, so it belongs
in the same window as the Immich v3 upgrade, which recreates it anyway. The
26,388-asset backfill should then run ONCE, on v3.

---

### Immich 2.7.5 -> v3.4.2: IN PROGRESS, stages 1--3 of 5 done (2026-12-17)

Stages 1, 2 and 3 ran on 2026-12-16/17 and each was verified independently of
the script's exit code. Stage 4 **aborted before changing anything** on a defect
in the repository's own archive logic, since fixed; it must be deployed and
retried. The live position, measured:

| | measured |
|---|---|
| `/srv/data/immich` | Btrfs subvolume (inode 256, was 273). Original preserved at `.premigration`. Four snapshots held |
| vector extension | `vchord 0.4.3` + `vector 0.8.1`. **`vectors` (pgvecto.rs) is gone** |
| application | still v2.7.5, healthy. Stage 4 is the version jump |
| images | both Immich images pinned by digest; `:release` gone. All five pinned images present locally, so no pull is needed |
| assets | 26,388, unchanged through every stage |
| machine learning | **fixed and live.** Stage 3's `apply` recreated `immich_server` with `IMMICH_MACHINE_LEARNING_URL`; Immich logged `Machine learning server became healthy (http://immich_machine_learning:3003)` |
| `smart_search` / `face_search` / `person` | still 0. The backfill has not been run; it is deliberately being run ONCE, on v3 |

The rest of this section is the plan as written before the stages ran, kept
because it is the reasoning the stages implement.

#### The plan

Immich **v3.0.0 removed pgvecto.rs**, and this database still uses it. The
migration to VectorChord is performed by Immich at startup and only by a version
that still understands pgvecto.rs, so the upgrade cannot be one step:

1. database image first, **while still on 2.7.5**, and let 2.7.5 reindex;
2. only then the application.

`docker compose pull && up -d` does both at once and lands a v3 server on a
database it refuses to open.

Measured first, and two of the measurements decided the shape of the work:

* **`/srv/data/immich` is inode 273 -- an ordinary directory, not a subvolume.**
  No snapshot of Immich can be taken, so there is no rollback. This is why
  `immich upgrade` refuses today, and it is right to. Stage 1 fixes it with the
  repository's existing `migrate-subvolume`: a reflink copy, so the 229 GB
  library is shared rather than duplicated, and the original is preserved.
* **`smart_search`, `face_search`, `person` and `asset_face` are all 0 rows**
  against 26,388 assets. Machine learning has produced nothing. That makes the
  reindex trivial, and it is a standing finding this upgrade does not fix.

Also measured: PostgreSQL **14.17**, and v3 supports `>= 14, < 20` -- **no
Postgres major upgrade is needed**. The N100 is x86-64-v3 and v3 requires v2 or
higher. 212 MB database, 229 GB library, 698 GB free.

Shipped in `c04c193`: a five-stage operator script whose stage 4 refuses a
pgvecto.rs database, two new suites, a runbook, and `:release` removed from
every Immich image in favour of tag + digest -- it resolved to v2.7.5 here while
**v4.0.0-rc.2** already existed upstream.

One more coupling is now explicit: the database image and the compose fragment
are a **matched pair**. The immich-app image ships its own `postgresql.conf` and
a `command:` block would replace the Cmd that loads it, so
`shared_preload_libraries` would never be set -- "no vector extension found",
caused by three lines of YAML. The old pgvecto.rs image requires exactly the
block the new one forbids. So **rollback is snapshot + checkout revision + image
pin, all three**, and `--rollback-plan` says why.

### ImmichFrame: implemented, not deployed, and currently unusable

The integration is complete and tested; the application cannot show photos
against this server. ImmichFrame v1.0.40.0 requires **Immich v3.3.0 or newer**
and this host runs **2.7.5**. Measured against the live server in a disposable
container: it starts and serves its own API, logs `Could not determine Immich
server version`, and `/api/Asset` returns 500. Downgrading the frame is not a
way out -- GHSA-m92v-p4vc-5vh9 forwarded the Immich API key across cross-origin
redirects in every release **through v1.0.38.0**, and the fix needs Immich
v3.2.0+. There is no release that is both current and 2.x-compatible.

So it ships **disabled**, with `checkup_immichframe` reporting the empty state
rather than hiding it, and the Immich upgrade -- itself gated on the Immich
Btrfs migration -- is what unblocks it.

`frame.ladomum.com` also resolves to **domum-core, the Pi**, on both paths:
UniFi has no record for it at all, and domum-core answers it from a wildcard.
See `backlog/QUEUE.md`.

---

## 3. MERGED BUT UNDEPLOYED

**The three reporting consequences are CLOSED.** Deployed 2026-11-18 via
`operator/domum-media-deploy-reporting-fixes.sh --confirm`, which installed
three binaries and the weekly-report unit, handed over to its own replacement
exactly once, verified every file by sha256, and recreated no container,
enabled no timer and deployed no image. Each is re-derived rather than
asserted:

| # | former consequence | now |
|---|---|---|
| 1 | an emptied backup heartbeat read as a successful backup | **closed** -- empty, whitespace-only and absent all answer rc=1; a valid marker still answers rc=0 |
| 2 | a scrub already running when the timer fires would mail a CRITICAL | **closed before its date** -- `btrfs_scrub_running` is in the installed binary; the Sun 2026-12-06 firing is no longer a known false alarm |
| 3 | the weekly HTML report was never sent | **the transport and the report are proven; the SCHEDULED send is not yet observed.** A manual `report weekly --email` on 2026-11-20 15:49 EST exited 0 and the operator **received** it. The first scheduled send is Sun 2026-11-22. Claiming this closed on 2026-11-18 was correct about the unit and wrong about the outcome, so it is not claimed closed until the timer's own send arrives. |

The deployment also retired a prerequisite: every `capabilities --has` token of
the selective-backup surface answered **2** (token unknown) before it and
answers **0** now, so `docs/OPERATOR-GATED-ACTIONS.md` items 2-5 are reachable
where they previously would have produced a usage error.

---

## 2a. CLOSED REGRESSION -- three commands printed nothing (2026-11-18 to 11-19)

**Closed 2026-11-19 by deploying `a598abd`**; the operator's
`sudo domum-media report weekly --stdout` now prints the report header. Kept
here because it is the reason a sha256-verified deployment is not, on its own,
evidence that a command RUNS.

**Found 2026-11-19 from the operator's own terminal**, where
`sudo domum-media report weekly --stdout` returned in 6 seconds having printed
nothing at all: not a header, not an error.

```
mreport_smart_interpretable "$dev"; interp=$?
```

Under `set -e` a bare simple command that fails IS the errexit trigger, so the
shell exits before `interp=$?` runs and the `case` written to handle the
non-zero answers is unreachable. That function returns **1** for a drive whose
SMART attributes all read alike and **2** for a table it cannot read; `/dev/sdb`
on this host reports all 30 attributes at `value=100`, so it returns 1.

It dies inside `checkup_collect_all`, which three commands run before printing
a line. Measured against the INSTALLED binary by line number:

| installed line | command | state |
|---|---|---|
| 7726 | `report weekly` | dead |
| 7873 | `health-notify` | dead |
| 8337 | `checkup` | dead |

**So for a day the host could neither report nor alert, and silence is this
project's healthy signal.** A host that has gone quiet looks exactly like a
healthy one.

**It arrived with the 2026-11-18 deployment**, which is why it is recorded here
rather than in the backlog: `a63ad199bfa2` -- production until that day -- has
**zero** occurrences of the shape and `f647aa2` has **two**.

Fixed on `main` in `b9ddc39` (PR #245), which also swept the shape and found
three more sites, one of them live: `do_backup_scope` printed nothing and
exited 1 for a path that is **not** in any enabled target's scope -- the
verdict vanished exactly when there was one to give. **Deployed with
`a598abd` on 2026-11-19.**

### 2b. Reporting verification after the fix (2026-11-20)

| item | state | how |
|---|---|---|
| Sunday's unit runs the right commands, in the right order, with the right prefixes | **verified** | installed unit text read 2026-11-20 |
| a send failure is recorded and raised | **verified in code and by 10 local suites** | curl failure -> `RESULT=failure` -> `checkup_weekly_report_delivery` CRITICAL -> mailed by the alert step; undeliverable alert fails the unit; delivery switched off or transport missing is CRITICAL in `checkup_notification_path` |
| no duplicate send | **verified in code** | `--scheduled` refuses a second send on a day with a recorded success; `--unless-reported` matches `INVOCATION_ID`, so a manual run never silences an alert |
| `checkup` and `health-notify` execute in production | **verified** (operator, 2026-11-20 20:34 UTC) | `checkup` prints its report, 0 critical; `health-notify --dry-run` reports `ACTION REQUIRED (1)` -- 0 critical, 1 action, 6 warnings, 26 healthy. The one action is the docker-socket-proxy finding below, so a real `health-notify` would mail it. |
| SMTP host, port, sender, recipient and TLS handshake | **verified** (operator, 2026-11-20), no credential printed | `enabled=1`; recipient the operator's own address; port 465 implicit TLS; both credential files `600 root:root`, non-empty (27 and 20 bytes); TLSv1.3 handshake completed with `-verify_return_error`, peer `CN=smtp.gmail.com`. The `Verification:` line itself was cut by the block's `head -8`; the handshake completing under `-verify_return_error` is what establishes it. |
| one controlled HTML report email | **sent, accepted, RECEIVED** (2026-11-20 15:49 EST) | `report weekly --email` printed `weekly report emailed -- domum-media weekly report - ACTION REQUIRED (1)` and exited 0. curl exits non-zero on any SMTP rejection including authentication, so exit 0 is server acceptance and proves the credentials. Inbox arrival is the operator's confirmation, not an inference. |
| the test cannot suppress Sunday | **verified** | the delivery record read `none` before AND after the send -- a manual `--email` writes nothing, so Sunday's `--scheduled` same-day check has nothing to match. Side effect: one 11-20 trend row was appended (every non-dry run does this). |

**Every weekly report will say ACTION REQUIRED until the docker-socket-proxy
finding is resolved, and the finding is misworded.** That container has never
been created -- the Compose change set is in the checkout and not applied -- so
`checkup` reports a service that was never deployed as *stopped*, and its
remedy `compose start docker-socket-proxy` would only fail (there is no
container to start). Never substitute `up -d`: that applies the whole change
set and recreates traefik and uptime-kuma on their staged images. On Sunday the
report is sent first and `--unless-reported` then suppresses the alert, so one
mail arrives, not two. Distinguishing "declared but never created" from
"stopped" in `checkup` is a small code change, not done here.

**One known gap, not fixed:** a scheduled report that dies BEFORE curl (a
render or MIME failure, a transport refusal, or delivery switched off) writes no
record, and `checkup_weekly_report_delivery` has no age check -- so after the
first success, a later silent failure keeps reading *"emailed on <old date>"*
as healthy. Every likely cause is caught by another CRITICAL, so the residual
is narrow. The fix is a staleness threshold (e.g. older than 8 days -> warning)
and needs its own small change and a deployment.

---

### What is still undeployed, and it is one deployment kind

The fast-forward moved the production **checkout** to `f647aa2`, so the Compose
change set is now *present in production and not applied*. Measured 2026-11-18:

| | in the checkout | in effect |
|---|---|---|
| `no-new-privileges` | 11 fragments | **no** -- traefik, plex and immich_server all report `SecurityOpt=[]` |
| Traefik behind a read-only Docker socket proxy | fragment present | **no** -- no `docker-socket-proxy` container exists |
| `domum-media-state-capture.{service,timer}` | present | **no** -- absent from `/etc/systemd/system` |
| Traefik's static config `traefik.yml` | `providers.docker.endpoint: tcp://docker-socket-proxy:2375` | **not yet -- and it takes effect on the next Traefik start.** See below. |

**TRAEFIK WILL LOSE EVERY LABEL-DEFINED ROUTE ON ITS NEXT RESTART.** Measured
2026-11-20: the running traefik bind-mounts
`/opt/domum-core-media/compose/proxy/traefik` as `/etc/traefik`, so the
fast-forward rewrote the static config of a RUNNING container. Traefik reads
static config only at startup (it started 2026-11-09, before the deployment),
so nothing has changed yet. But a reboot, a Docker restart or a Traefik restart
makes it look for the Docker API at `docker-socket-proxy:2375`, which does not
exist, and every service routed by labels becomes unreachable over HTTPS. Its
mounts still include `/var/run/docker.sock`, so the old config would work; the
new one has nothing to talk to. Either the Compose rollout (pinned images) or a
deliberate revert of that one file has to precede any restart. Both are
production changes and the operator's decision.

**Fixed in the repository, NOT yet deployed.** `traefik.yml` is restored
byte-for-byte to the file the running Traefik loaded at its 2026-11-09 start
(sha256 `7e5ba716…`, identical to `a63ad19`'s), and the proxy endpoint moved to
`traefik-socket-proxy.yml`, selected only by the compose definition's
`--configFile=`. Validated with disposable containers from the running image
id `9c3b91d5…`: the restored file discovered all seven label routers; the file
production has now discovered none. Until the fast-forward lands, the hazard
stands.

**This is sharper than it was before the fast-forward, not softer.** Any
command that reconciles -- `domum-media apply`, and therefore `update` --
would now apply the hardening to every container as a side effect, because the
fragments it reads are already there. `compose up -d` recreates any container
whose image changed, and two running images are dangling with newer images
staged under the same tag, so such a reconcile would carry an unreviewed
application upgrade for traefik and uptime-kuma. Pin the running image IDs
before any deliberate rollout, and do not reach for `apply` as a convenience
in the meantime.

---

## 4. BLOCKED, by kind of blocker

A blocker recorded as the wrong kind sends the next reader down the wrong path:
a privilege blocker is retired by one privileged command, an approval blocker
only by the operator deciding, and an instruction blocker not at all until the
instruction changes. **A blocker is a property of a STEP, not of a command or a
feature.**

| kind | items |
|---|---|
| **privilege** (root; `sudo -n` answers *a password is required*, 0 NOPASSWD entries, measured 2026-11-18) | reading the image-archive sizes; traversing the Docker volume root; installing the state-capture units; running any `storage` subcommand |
| **approval** (production boundary) | the Compose hardening rollout; the kernel reboot -- now **also gated on the Traefik config** (section 3);  activating a backup target; a real quiesced capture; a production image upgrade |
| **instruction** (standing prohibition) | copying the off-host recovery key; capturing live production state to a scratch directory, because the capture's declared purpose is to copy credentials |
| **hardware / scale** | a fresh-host restore (a second machine); a full Immich restore (~130 GiB) |

**Disaster-recovery position, unchanged.** The cloud repository is
immich-only by design, so the five media services' state and the image
archives have no off-site copy; no encrypted state pack has ever left this
SSD; the operator's own key has never opened one; nothing is
`FULL RECOVERY VERIFIED`. The mechanism is proven end to end against a
disposable key and a disposable repository -- which is a proven mechanism, not
off-site protection.

---

## 5. NEXT ACTIONS, in order

**Next operational milestone: Sunday 2026-11-22 08:10 EST -- the first
scheduled weekly report.** It is the one part of the reporting work that no
check on this host can stand in for.

1. ~~Finish the reporting verification~~ -- **done 2026-11-20** (section 2b):
   checkup and health-notify run, SMTP and TLS verified, one manual report
   sent and received, delivery record untouched.
2. **Confirm Sunday's report arrived.** It is the only part not yet observed:
   the transport is proven, the timer's own send is not. Afterwards,
   `/var/lib/domum-media/weekly-report.env` should read `RESULT=success` with
   that day's `SENT_DATE`; a `failure` there is raised by `checkup` as a
   CRITICAL. If no mail and no record, `systemctl status
   domum-media-weekly-report.service` tells whether the unit ran at all.
3. **Deploy the Traefik static-config fix BEFORE any restart** (section 3).
   Fixed in the repository; deploying it is a checkout fast-forward only -- no
   restart, no recreate, no image. *Needs approval.*
4. **Plan the kernel reboot** -- **blocked by item 3**, and 6.12.117 is installed and 6.12.111 is
   running, `reboot-required` since 2026-11-15 06:03 (re-checked 2026-11-20).
   Every timer is `Persistent=true`, so missed jobs run immediately on boot,
   `snapshot prune` among them. Measured 2026-11-19: nothing is overdue, so a
   prompt reboot replays nothing. Avoid being *down across* 02:30-05:00 or
   Sunday 03:00-08:30, and prefer AFTER Sunday's report so the first scheduled
   send is not confounded with a reboot. *Needs approval.*
5. **Stage the Compose security rollout** -- per service, with each running
   image ID pinned so a configuration change cannot carry an upgrade, Immich
   last in its own phase. The fragments sit in production's checkout, so
   `domum-media apply` and `update` stay off-limits until then: either would
   apply them unreviewed and recreate traefik and uptime-kuma on their staged
   newer images. *Needs approval.*
6. **Finish off-site application-state backup** -- the commands are deployed,
   so `docs/OPERATOR-GATED-ACTIONS.md` items 2-5 are runnable. What remains is
   the operator's: a destination for the packs, installing and enabling the
   capture timer, and the key-custody step no work on this host can replace.
7. **Add a staleness check to the weekly-report delivery finding** (section
   2b). Small, needs a deployment; not urgent while the first send is pending.
8. **Verify recovery independently** -- a fresh-host restore needs a second
   machine, and a full Immich restore is ~130 GiB. Nothing on this host is
   `FULL RECOVERY VERIFIED` and nothing here changes that.

---

## 6. What this file deliberately does not do

- **It asserts no per-service protection state.** Which service is protected is
  live state that changes; pinning it in a document is how a stale invariant
  aborted a correct production deployment at its own verification stage.
- **It carries no commit count and no baked revision in prose.** Section 1
  gives the commands instead.
- **It does not promote a weaker claim.** "The mechanism is proven" is not "the
  data is protected off-site", and "the capture restores" is not "the
  application runs against it".
