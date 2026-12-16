# Immich 2.7.5 → v3.4.2

**Measured 2026-12-15.** Every number here came from the live host; re-measure
before acting, because a runbook that is read six months later is a claim about
a machine nobody checked.

## Why this cannot be one step

Immich **v3.0.0 removed pgvecto.rs**. This host's database still uses it:

```
vector extension : vectors 0.2.0
database image   : tensorchord/pgvecto-rs:pg14-v0.2.0
                   sha256:739cdd626151ff1f796dc95a6591b55a714f341c737e27f045019ceabf8e8c52
```

That digest is, character for character, the one Immich's own upgrading guide
names in its *"remove this line"* example. This installation is the textbook
case the guide was written for.

The migration from pgvecto.rs to VectorChord is performed **by Immich, at
startup**, and only by a version that still understands pgvecto.rs. v3 does
not. So the order is forced:

1. change the **database image** first, while Immich is still **2.7.5**, and
   let 2.7.5 do the reindex;
2. only then upgrade the **application** to v3.

`docker compose pull && docker compose up -d` does both at once and lands a v3
server on a database it refuses to open. That is the outage this procedure
exists to prevent.

## What was verified before writing this

| | |
|---|---|
| Immich | v2.7.5, revision `95e57a24cb11` |
| PostgreSQL | **14.17**. Immich v3 supports `>= 14, < 20`, so **no major Postgres upgrade is needed** |
| CPU | Intel N100, **x86-64-v3** — v3 requires x86-64-v2 or higher |
| Assets | **26,388** |
| Database size | **212 MB** |
| Library | **229 GB** at `/srv/data/immich/library` |
| Free space | 698 GB |
| `/srv/data/immich` | **an ordinary directory, inode 273 — NOT a Btrfs subvolume** |
| Embeddings | `smart_search`, `face_search`, `person`, `asset_face` — **all 0 rows** |

Two of those decide the shape of the work.

**`/srv/data/immich` is not a subvolume**, so **no snapshot of Immich can be
taken**, so there is no rollback. This is exactly why `domum-media immich
upgrade` refuses today, and it is correct to refuse. Stage 1 fixes it.

**The embedding tables are empty.** Smart Search and Face Recognition have
produced nothing for 26,388 assets. For the upgrade that is good news — the
VectorChord reindex has nothing to reindex and will be quick — but it is also a
standing finding in its own right: machine learning is not working, and this
upgrade will not fix it. See "After" below.

## Stages

Run `operator/domum-media-immich-v3-upgrade.sh`. Without `--confirm` it
measures, prints the plan and changes nothing; run it that way first and read
the output.

**It needs the current `main` deployed first.** Its preflight asks
`capabilities --has config-read-write`, and the binary installed today answers
`2` — token unknown — because that command ships with this work. The script
says so and stops before measuring anything, rather than failing three stages
in.

```bash
sudo /opt/domum-core-media/operator/domum-media-immich-v3-upgrade.sh
```

### Stage 1 — make rollback possible

```bash
sudo /opt/domum-core-media/operator/domum-media-immich-v3-upgrade.sh --confirm --from=1 --to=1
```

Converts `/srv/data/immich` into a Btrfs subvolume using the repository's
existing, five-times-used `storage migrate-subvolume`. The copy is
`cp -a --reflink=always`, so the 229 GB library is **shared, not duplicated**:
near-instant, almost no extra space. The original is **preserved** at
`/srv/data/immich.premigration` and nothing deletes it. A proof snapshot is
taken while the service is still stopped.

This stage is worth doing **whether or not the upgrade goes ahead** — it is the
difference between Immich having a rollback point and not having one.

### Stage 2 — pin what is running

Pins the server and machine-learning images to v2.7.5 **by digest**. Those
digests are what is running right now, so no container changes. What it removes
is the floating `:release` tag — with that in place any later pull could cross a
major version (**v4.0.0-rc.2 already exists upstream**) and cross the pgvecto.rs
removal, with no decision taken and no snapshot held.

### Stage 3 — database to VectorChord, still on Immich 2.7.5

Takes a fresh backup **and** a snapshot first, then switches the database to:

```
ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0
sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23
```

the **dual** image — VectorChord *and* pgvecto.rs. Both, because Immich reads
the old columns with one and writes the new ones with the other, in a single
startup.

The stage does not finish on a healthy container. It requires
`pg_extension` to actually contain `vchord`, and says so if it does not:

> *a healthy container is not a migrated database. Do not run stage 4.*

### Stage 4 — application to v3.4.2

Snapshots, then pins:

```
ghcr.io/immich-app/immich-server:v3.4.2
sha256:fc880c1bf665b4aab1e74c15e56ab871225989cd546536e6b77e771869af06bd
ghcr.io/immich-app/immich-machine-learning:v3.4.2
sha256:739405742a79bd7447227c553bb62ed5491aa36acf00bc667af7f9c93b6fae91
```

v3.4.2 is the latest **stable** release (2026-11-18). v4.0.0 is in release
candidate and is not a target.

**This stage refuses to run if the database is still on pgvecto.rs.** That
refusal is the entire reason the staging exists, and
`tests/immich-v3-upgrade-stages-smoke.sh` section 9 removes the gate to prove
the bad case really would happen without it.

### Stage 5 — verify

Checks version, both healths, the vector extensions, the asset count against a
baseline **you supply** (`DOMUM_IMMICH_EXPECT_ASSETS=26388`), and that the
container can see originals. It then prints what it did **not** verify, because
those are the claims someone would otherwise assume.

## Rollback

```bash
sudo /opt/domum-core-media/operator/domum-media-immich-v3-upgrade.sh --rollback-plan
```

It prints real commands: `rollback list`, `rollback show <id>`,
`rollback apply <id> --dry-run`, `rollback apply <id>`, or
`immich rollback` for the newest Immich point.

Rollback is **three things together**:

1. **the data** — restore the pre-upgrade snapshot;
2. **the revision** — `git -C /opt/domum-core-media checkout <pre-upgrade sha>`;
3. **the image pins** — back to v2.7.5 and the pgvecto.rs image.

All three, because:

* re-pinning v2.7.5 **without** restoring the snapshot gives an old application
  on a forward-migrated schema — a third state nobody has tested. Immich's own
  documentation says downgrading is not supported, and *"after switching to
  VectorChord, you should not downgrade Immich below 1.133.0"*;
* re-pinning the pgvecto.rs image **without** reverting the checkout leaves that
  image with no `shared_preload_libraries`, because
  `compose/photos/immich.yml` no longer carries the `command:` block it
  requires. The database would come up with no vector extension.

That coupling is deliberate and is asserted by
`tests/immich-postgres-contract-smoke.sh`, which starts the real image both
ways and shows `shared_preload_libraries` going from `vchord.so,vectors.so` to
empty when a `command:` block is present.

## After the upgrade

* **ImmichFrame becomes viable.** It requires Immich v3.3.0+; see
  `docs/SETUP-IMMICHFRAME.md`. Its DNS still points at the wrong host.
* **Machine learning still needs attention.** The embedding tables were empty
  *before* this upgrade and nothing here populates them. Run Smart Search and
  Face Detection from the admin UI and watch the row counts move. Until they
  do, search quality is unchanged and nothing in this procedure claims
  otherwise.
* **The next backup is written by a v3 schema.** Every restore rehearsal before
  it was of a 2.x schema. Prove a v3 backup restores, off-host, before treating
  the off-site copy as a recovery point again.
