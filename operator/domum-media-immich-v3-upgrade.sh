#!/usr/bin/env bash
# Immich 2.7.5 -> v3.4.2, in stages, on a host whose photographs are
# irreplaceable and whose Immich state is not yet snapshottable.
#
# WHY THIS IS NOT ONE STEP, AND MUST NOT BE
#
# Immich v3.0.0 REMOVED pgvecto.rs. This host's database still uses it
# (`vectors 0.2.0`, image tensorchord/pgvecto-rs:pg14-v0.2.0 -- the exact
# digest Immich's own upgrading guide names in its "remove this" line). The
# migration to VectorChord is performed BY IMMICH, AT STARTUP, and only by a
# version that still understands pgvecto.rs. v3 does not. So:
#
#     upgrade the database image first, on 2.7.5, and let 2.7.5 reindex
#     then, and only then, upgrade the application to v3
#
# A single `docker compose pull && up -d` does both at once and arrives at a v3
# server pointing at a pgvecto.rs database it refuses to open. That is the
# failure the staging exists to prevent, and it is the one the floating
# `:release` tag would have produced on its own.
#
# STAGES. Each is idempotent, each verifies before it advances, and each can be
# the last one run. State lives in the production config and in the database,
# never in a file this script owns, so "where am I" is always answered by
# measuring rather than by remembering.
#
#   1  make rollback possible   storage migrate-subvolume immich
#   2  pin what is running      v2.7.5 by digest; removes the :release landmine
#   3  database to VectorChord  still on 2.7.5; Immich reindexes
#   4  application to v3.4.2
#   5  verify                   version, health, assets, originals, search
#
# WHAT IT NEVER DOES: it never deletes a photograph, never drops a database,
# never removes a snapshot or a .premigration, never restores over production,
# never touches the media tier, and never advances a stage whose predecessor it
# could not verify. It refuses rather than guesses.
#
# ROLLBACK is snapshot + checkout revision + image pin, ALL THREE, because the
# compose fragment and the database image are a matched pair. See
# docs/IMMICH-V3-UPGRADE.md; --rollback-plan prints it with the live values.
set -euo pipefail

CLI="${DOMUM_IMMICH_CLI:-/usr/local/bin/domum-media}"

# Pinned here AND in the repository's defaults. Both, deliberately: these are
# what this run installs, and a reader comparing them against config/ or bin/
# should find them identical. If they ever differ, that is a finding.
SERVER_V2='ghcr.io/immich-app/immich-server:v2.7.5@sha256:c15bff75068effb03f4355997d03dc7e0fc58720c2b54ad6f7f10d1bc57efaa5'
ML_V2='ghcr.io/immich-app/immich-machine-learning:v2.7.5@sha256:a2501141440f10516d329fdfba2c68082e19eb9ba6016c061ac80d23beadf7f3'
SERVER_V3='ghcr.io/immich-app/immich-server:v3.4.2@sha256:fc880c1bf665b4aab1e74c15e56ab871225989cd546536e6b77e771869af06bd'
ML_V3='ghcr.io/immich-app/immich-machine-learning:v3.4.2@sha256:739405742a79bd7447227c553bb62ed5491aa36acf00bc667af7f9c93b6fae91'
PG_DUAL='ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23'
PG_LEGACY_MATCH='pgvecto-rs'

CONFIRM=0
FROM=1
TO=5
ROLLBACK_PLAN=0
for a in "$@"; do
  case "$a" in
    --confirm)        CONFIRM=1 ;;
    --from=*)         FROM="${a#*=}" ;;
    --to=*)           TO="${a#*=}" ;;
    --rollback-plan)  ROLLBACK_PLAN=1 ;;
    -h|--help)
      cat <<'USAGE'
Usage: domum-media-immich-v3-upgrade.sh [--confirm] [--from=N] [--to=N] [--rollback-plan]

  Without --confirm it MEASURES and reports what each stage would do, and
  changes nothing. Run it that way first; the report is the plan.

  --from / --to  run a range of stages (1-5). Default 1-5. A stage whose work
                 is already done reports so and is skipped, so re-running after
                 an interruption is safe.
  --rollback-plan  print the rollback for the CURRENT state and exit.

Stages: 1 subvolume  2 pin v2.7.5  3 database to VectorChord  4 app to v3.4.2
        5 verify
USAGE
      exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$a" >&2; exit 64 ;;
  esac
done

abort() { printf '\nABORT: %s\n' "$*" >&2; exit 1; }
# A gate that must stop a REAL run but only describe itself in a dry run. The
# dry run's premise is that the earlier stages will have run first, so aborting
# on a precondition those stages establish would report a failure that is not
# one -- and an operator who reads "ABORT" in a plan stops reading the plan.
gate_abort() {
  if [ "${CONFIRM:-0}" -eq 1 ]; then
    abort "$*"
  fi
  printf '  WOULD REFUSE (unless the earlier stage has run): %s\n' "$*"
  return 0
}
say()   { printf '  %s\n' "$*"; }
head2() { printf '\n== %s ==\n' "$*"; }
plan()  { printf '  WOULD: %s\n' "$*"; }

# DOMUM_IMMICH_REHEARSAL=1 relaxes the root gate and NOTHING else, so the
# stage gating can be driven by a suite. It cannot reach production: it
# requires DOMUM_IMMICH_CLI to point away from the installed binary, and the
# default IS the installed binary, so a real run can never satisfy it.
if [ "${DOMUM_IMMICH_REHEARSAL:-0}" = "1" ]; then
  case "$CLI" in
    /usr/local/bin/domum-media)
      abort "DOMUM_IMMICH_REHEARSAL=1 but DOMUM_IMMICH_CLI is still the installed binary. A rehearsal must point it at a disposable stand-in." ;;
  esac
  say "REHEARSAL: root gate relaxed; CLI is $CLI"
else
  [ "$(id -u)" -eq 0 ] || abort "must run as root: it changes the production configuration and recreates containers"
fi
[ -x "$CLI" ] || abort "not executable: $CLI"
command -v jq >/dev/null 2>&1 || abort "jq is required"
command -v docker >/dev/null 2>&1 || abort "docker is required"

# CAPABILITY PREFLIGHT, before anything is measured or touched.
#
# This script's first draft called `storage path`, `storage snapshot`,
# `storage rollback` and `config get` -- and the INSTALLED binary had none of
# them. It would have failed at its first measurement, after printing a
# confident banner. `capabilities --has` is the stable surface for exactly this
# question: 0 supported, 1 absent, 2 token unknown.
NEEDED_CAPS="config-read-write service-migration pre-upgrade-point archive-image"
if ! "$CLI" capabilities >/dev/null 2>&1; then
  abort "the installed CLI has no 'capabilities' command, so it predates everything this script needs. Deploy the current main first."
fi
MISSING=""
for cap in $NEEDED_CAPS; do
  "$CLI" capabilities --has "$cap" >/dev/null 2>&1 || MISSING="$MISSING $cap"
done
[ -z "$MISSING" ] || abort "the installed CLI is missing:$MISSING
Deploy the current main first -- these capabilities ship with it. Nothing has been read or changed."
[[ "$FROM" =~ ^[1-5]$ && "$TO" =~ ^[1-5]$ && "$FROM" -le "$TO" ]] \
  || abort "--from/--to must be 1..5 with from <= to"

# ---------------------------------------------------------------------------
# Measurement helpers. Every one of these asks the live system. None reads a
# note this script wrote earlier: a resumable procedure that trusts its own
# bookkeeping resumes into a state that is not there any more.
# ---------------------------------------------------------------------------
cfg_value() {  # $1 = key; prints the EFFECTIVE value, defaults applied
  "$CLI" config get "$1" 2>/dev/null || true
}
# There is no `storage path` subcommand -- the first draft of this script
# invented four commands that do not exist, which is why the capability
# preflight below now runs before anything else. The state root IS a config
# key, so ask for that.
immich_path() {
  local root
  root="$("$CLI" config get DOMUM_DATA_ROOT 2>/dev/null)" || root=""
  printf '%s/immich' "${root:-/srv/data}"
}
# A Btrfs subvolume root always has inode 256. Checked that way rather than by
# parsing `btrfs subvolume show`, which needs root and whose output has changed
# format between versions.
#
# The override is REHEARSAL-ONLY and double-guarded: a suite cannot create a
# real subvolume unprivileged, so without it the stage-3 and stage-4 happy
# paths are undrivable and the gates they depend on are untested. It is
# inert unless DOMUM_IMMICH_REHEARSAL is also 1, which itself refuses to run
# against the installed binary.
is_subvolume() {
  if [ "${DOMUM_IMMICH_REHEARSAL:-0}" = "1" ] && [ "${DOMUM_IMMICH_FAKE_SUBVOL:-0}" = "1" ]; then
    return 0
  fi
  [ "$(stat -c '%i' "$1" 2>/dev/null || echo 0)" = "256" ]
}
pg_running()       { [ "$(docker inspect -f '{{.State.Running}}' immich_postgres 2>/dev/null || echo false)" = "true" ]; }
psql_q() {  # $1 = SQL; empty output on any failure, never a false positive
  pg_running || return 1
  docker exec immich_postgres psql -U "${IMMICH_DB_USERNAME:-postgres}" \
    -d "${IMMICH_DB_DATABASE_NAME:-immich}" -tAc "$1" 2>/dev/null
}
vector_extensions() { psql_q "select string_agg(extname,' ' order by extname) from pg_extension where extname in ('vchord','vector','vectors');" | tr -d '\r'; }
# The HTTP client is MEASURED, not assumed.
#
# The first version of this ran `wget -qO- http://127.0.0.1:2283/...`. The
# immich-server image has NO wget. Measured on this host 2026-12-16, in the
# running v2.7.5 container and in the v3.4.2 image: `curl` and `node` are
# present, `wget` is absent in both. So every call returned an empty string,
# the state report printed `immich version : unreadable`, and stage 3's
# version gate -- which exists to stop the stages running OUT OF ORDER, the
# most dangerous mistake available here -- would have refused a host that was
# in exactly the right state. A gate that cannot read its input is not a
# safety mechanism; it is an outage with a reassuring message.
#
# This is the same mistake as the four invented CLI commands: a dependency
# asserted instead of measured. curl is tried first and wget second, so an
# image that ever ships only wget still works. If NEITHER is present the
# function says so on STDERR rather than returning the empty string that a
# non-answering server would also produce -- "I had no way to ask" and "it did
# not answer" are different findings and must not look alike.
server_version() {
  local v=""
  if docker exec immich_server sh -c 'command -v curl' >/dev/null 2>&1; then
    v="$(docker exec immich_server curl -fsS --max-time 10 \
         http://127.0.0.1:2283/api/server/version 2>/dev/null || true)"
  elif docker exec immich_server sh -c 'command -v wget' >/dev/null 2>&1; then
    v="$(docker exec immich_server sh -c 'wget -qO- http://127.0.0.1:2283/api/server/version 2>/dev/null' 2>/dev/null || true)"
  else
    echo "server_version: immich_server has neither curl nor wget, so the running version cannot be read from inside the container" >&2
    return 1
  fi
  [ -n "$v" ] || return 1
  jq -r '"\(.major).\(.minor).\(.patch)"' <<< "$v" 2>/dev/null
}
container_image() { docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null || true; }
health_of()       { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null || echo missing; }

wait_healthy() {  # $1 = container, $2 = seconds
  local i=0 h
  while [ "$i" -lt "$2" ]; do
    h="$(health_of "$1")"
    [ "$h" = "healthy" ] && return 0
    [ "$h" = "running" ] && return 0
    sleep 5; i=$((i+5))
  done
  return 1
}

# ---------------------------------------------------------------------------
# The state report. Printed every run, --confirm or not, because an operator
# reading this output must be able to see where the host is without trusting a
# sentence this script wrote about it.
# ---------------------------------------------------------------------------
IMMICH_PATH="$(immich_path)"
printf '== Immich v3 upgrade: measured state ==\n'
say "immich state path  : $IMMICH_PATH"
if is_subvolume "$IMMICH_PATH"; then
  say "  btrfs subvolume  : YES -- snapshots, and therefore rollback, are possible"
  SUBVOL=1
else
  say "  btrfs subvolume  : NO  -- an ordinary directory. NO snapshot can be taken,"
  say "                     so a failed upgrade could not be rolled back. Stage 1."
  SUBVOL=0
fi
PG_CFG="$(cfg_value IMMICH_POSTGRES_IMAGE)"
SRV_CFG="$(cfg_value IMMICH_SERVER_IMAGE)"
say "configured postgres: ${PG_CFG:-<unset, falling back to the built-in default>}"
say "configured server  : ${SRV_CFG:-<unset, falling back to the built-in default>}"
say "running postgres   : $(container_image immich_postgres)  [$(health_of immich_postgres)]"
say "running server     : $(container_image immich_server)  [$(health_of immich_server)]"
LIVE_VER="$(server_version || echo 'unreadable')"
say "immich version     : $LIVE_VER"
EXTS="$(vector_extensions)"
say "vector extensions  : ${EXTS:-<could not read the database>}"

case "$EXTS" in
  *vchord*) ON_VCHORD=1 ;;
  *)        ON_VCHORD=0 ;;
esac

if [ "$ROLLBACK_PLAN" -eq 1 ]; then
  head2 "Rollback for the state above"
  cat <<ROLLBACK
  Rollback is THREE things together, because the compose fragment and the
  database image are a matched pair (compose/photos/immich.yml says why):

    1. the data        restore the newest pre-upgrade recovery point:
                       sudo $CLI rollback list
                       sudo $CLI rollback show <id>
                       sudo $CLI rollback apply <id> --dry-run
                       sudo $CLI rollback apply <id>
                       (or, for the newest Immich point: sudo $CLI immich rollback)
    2. the revision    the fragment must match the image:
                       git -C /opt/domum-core-media checkout <pre-upgrade sha>
    3. the image pins  sudo $CLI config set IMMICH_SERVER_IMAGE '$SERVER_V2'
                       sudo $CLI config set IMMICH_MACHINE_LEARNING_IMAGE '$ML_V2'
                       sudo $CLI config set IMMICH_POSTGRES_IMAGE 'tensorchord/pgvecto-rs:pg14-v0.2.0'
                       sudo $CLI apply

  Doing 3 WITHOUT 1 is not a rollback. Immich v3 migrates the schema forward on
  first start; re-pinning v2.7.5 against an already-migrated database gives you
  an old application and a new schema, which is a third state nobody tested.

  Doing 3 WITHOUT 2 leaves the pgvecto.rs image with no shared_preload_libraries
  and the database will not load its vector extension.
ROLLBACK
  exit 0
fi

if [ "$CONFIRM" -eq 0 ]; then
  printf '\n  DRY RUN -- nothing below is executed. Re-run with --confirm.\n'
fi

run() {  # execute, or describe, one step
  if [ "$CONFIRM" -eq 1 ]; then
    say "running: $*"
    "$@" || return 1
  else
    plan "$*"
  fi
  return 0
}

# ===========================================================================
# STAGE 1 -- make rollback possible
# ===========================================================================
if [ "$FROM" -le 1 ] && [ "$TO" -ge 1 ]; then
  head2 "Stage 1: convert $IMMICH_PATH to a Btrfs subvolume"
  if [ "$SUBVOL" -eq 1 ]; then
    say "already a subvolume -- nothing to do"
  else
    say "This is the gate. Until it is done, '\$CLI immich upgrade' correctly"
    say "refuses, because no pre-upgrade snapshot can exist."
    say "The copy is reflink (cp -a --reflink=always), so the 229 GB library"
    say "is SHARED rather than duplicated: near-instant, almost no extra space."
    say "The original is PRESERVED at ${IMMICH_PATH}.premigration and nothing"
    say "deletes it. Immich is stopped for the duration and restarted after."
    run "$CLI" storage migrate-subvolume immich \
      || abort "stage 1 failed. The migration is transactional and reports what it did; nothing was lost. Read its output before retrying."
    if [ "$CONFIRM" -eq 1 ]; then
      is_subvolume "$IMMICH_PATH" \
        || abort "stage 1 reported success but $IMMICH_PATH is still not a subvolume (inode $(stat -c '%i' "$IMMICH_PATH")). Refusing to continue: a successful exit code is not the outcome."
      say "verified: $IMMICH_PATH is now a Btrfs subvolume"
      SUBVOL=1
    fi
  fi
fi

# ===========================================================================
# STAGE 2 -- pin what is running, before anything can pull
# ===========================================================================
if [ "$FROM" -le 2 ] && [ "$TO" -ge 2 ]; then
  head2 "Stage 2: pin the RUNNING versions by digest"
  say "These digests are what is running right now, so this changes no container."
  say "What it removes is the floating ':release' tag: with it in place, any"
  say "later pull could cross a major version -- v4.0.0-rc.2 already exists --"
  say "and cross the pgvecto.rs removal with no snapshot held."
  case "$SRV_CFG" in
    *"@sha256:"*) say "server already pinned by digest" ;;
    *)            run "$CLI" config set IMMICH_SERVER_IMAGE "$SERVER_V2" || abort "stage 2: could not pin the server image" ;;
  esac
  ML_CFG="$(cfg_value IMMICH_MACHINE_LEARNING_IMAGE)"
  case "$ML_CFG" in
    *"@sha256:"*) say "machine-learning already pinned by digest" ;;
    *)            run "$CLI" config set IMMICH_MACHINE_LEARNING_IMAGE "$ML_V2" || abort "stage 2: could not pin the machine-learning image" ;;
  esac
fi

# ===========================================================================
# STAGE 3 -- the database: pgvecto.rs -> VectorChord, STILL ON 2.7.5
# ===========================================================================
if [ "$FROM" -le 3 ] && [ "$TO" -ge 3 ]; then
  head2 "Stage 3: database to VectorChord, with Immich still on 2.7.5"
  if [ "$ON_VCHORD" -eq 1 ]; then
    say "vchord is already installed ($EXTS) -- stage 3 is done"
  else
    # Version first, THEN the snapshot gate. Someone already on v3 needs to
    # hear that they are past the only version that can perform this
    # migration -- not "go make a subvolume", which is work that would not
    # help them. The more specific refusal goes first.
    case "$LIVE_VER" in
      2.*) say "running $LIVE_VER, which still understands pgvecto.rs -- correct for this stage" ;;
      3.*|4.*) gate_abort "stage 3 refused: Immich is already $LIVE_VER, which cannot migrate a pgvecto.rs database -- the stages were run OUT OF ORDER. Do not continue; restore the pre-upgrade snapshot." ;;
      *) gate_abort "stage 3 refused: could not read the Immich version, and this stage must not run blind" ;;
    esac
    [ "$SUBVOL" -eq 1 ] \
      || gate_abort "stage 3 refused: $IMMICH_PATH is not a subvolume, so no snapshot can be taken and this stage would be unrecoverable. Run stage 1 first."
    say "A fresh backup and a recovery point FIRST, before any mutation."
    # `backup run --service` does not exist either. The nightly backup is its
    # own binary, and whether a recent one SUCCEEDED is the question that
    # matters -- a backup taken now by this script would be the same backup the
    # timer takes, and triggering one is not evidence it worked.
    if [ -r /var/log/domum-media/last-success ]; then
      LAST_OK="$(cat /var/log/domum-media/last-success 2>/dev/null || true)"
      say "last successful backup: ${LAST_OK:-unreadable}"
    else
      LAST_OK=""
      say "last successful backup: /var/log/domum-media/last-success is unreadable"
    fi
    if [ -z "$LAST_OK" ]; then
      gate_abort "stage 3 refused: no recorded successful backup. Run /usr/local/bin/domum-media-backup and confirm it succeeds before migrating a database."
    fi
    # `storage pre-upgrade-point` is the purpose-built one: it snapshots AND
    # binds the image identity that wrote the state, which is what a rollback
    # needs. `snapshot create` is fleet-wide and records no image.
    run "$CLI" storage pre-upgrade-point immich --archive-image \
      || abort "stage 3: could not create a pre-upgrade recovery point. Nothing has been changed."
    say "Switching the database image to the DUAL image -- VectorChord AND"
    say "pgvecto.rs. Both, because Immich reads the old columns with pgvecto.rs"
    say "and writes the new ones with VectorChord, in one startup."
    run "$CLI" config set IMMICH_POSTGRES_IMAGE "$PG_DUAL" \
      || abort "stage 3: could not set the database image"
    say "Applying. The compose fragment for this image declares NO command: and"
    say "NO healthcheck:, because the image ships both -- see the fragment."
    run "$CLI" apply || abort "stage 3: apply failed. Read its output; the snapshot above is the rollback point."
    if [ "$CONFIRM" -eq 1 ]; then
      wait_healthy immich_postgres 300 || abort "stage 3: the database did not become healthy within 300s. Snapshot 'pre-vectorchord' is the rollback point."
      wait_healthy immich_server 600   || abort "stage 3: the server did not become healthy within 600s. It may still be reindexing -- check 'docker logs immich_server' before rolling back."
      EXTS="$(vector_extensions)"
      case "$EXTS" in
        *vchord*) say "verified: vector extensions are now '$EXTS'" ;;
        *) abort "stage 3: the containers are healthy but vchord is NOT installed (extensions: '${EXTS:-unreadable}'). A healthy container is not a migrated database. Do not run stage 4." ;;
      esac
      say "reindex evidence: $(docker logs immich_server 2>&1 | grep -ci 'reindex' || true) reindex line(s) in the server log"
    fi
  fi
fi

# ===========================================================================
# STAGE 4 -- the application
# ===========================================================================
if [ "$FROM" -le 4 ] && [ "$TO" -ge 4 ]; then
  head2 "Stage 4: Immich to v3.4.2"
  case "$LIVE_VER" in
    3.4.2) say "already running 3.4.2 -- stage 4 is done" ;;
    *)
      if [ "$CONFIRM" -eq 1 ] || [ "$ON_VCHORD" -eq 1 ] || [ "$CONFIRM" -eq 0 ]; then
        EXTS="$(vector_extensions)"
        case "$EXTS" in
          *vchord*) : ;;
          *) gate_abort "stage 4 REFUSED: the database is still on '${EXTS:-unreadable}'. v3 removed pgvecto.rs and will not open this database. Run stage 3 first. This refusal is the whole reason the stages exist." ;;
        esac
      fi
      case "$(cfg_value IMMICH_POSTGRES_IMAGE)" in
        *"$PG_LEGACY_MATCH"*) gate_abort "stage 4 REFUSED: the configured database image is still the pgvecto.rs one. v3 cannot use it." ;;
      esac
      [ "$SUBVOL" -eq 1 ] \
        || gate_abort "stage 4 refused: no snapshot is possible. Run stage 1 first."
      run "$CLI" storage pre-upgrade-point immich --archive-image \
        || abort "stage 4: could not create a pre-upgrade recovery point. Nothing has been changed."
      run "$CLI" config set IMMICH_SERVER_IMAGE "$SERVER_V3" || abort "stage 4: could not set the server image"
      run "$CLI" config set IMMICH_MACHINE_LEARNING_IMAGE "$ML_V3" || abort "stage 4: could not set the machine-learning image"
      run "$CLI" apply || abort "stage 4: apply failed. Snapshot 'pre-immich-v3' is the rollback point."
      if [ "$CONFIRM" -eq 1 ]; then
        wait_healthy immich_server 900 || abort "stage 4: the server did not become healthy within 900s. v3 runs schema migrations on first start; check 'docker logs immich_server' before rolling back."
        LIVE_VER="$(server_version || echo unreadable)"
        [ "$LIVE_VER" = "3.4.2" ] \
          || abort "stage 4: the container is healthy but reports version '$LIVE_VER', not 3.4.2. A healthy container is not an upgraded application."
        say "verified: Immich reports $LIVE_VER"
      fi ;;
  esac
fi

# ===========================================================================
# STAGE 5 -- verify, and say plainly what was NOT verified
# ===========================================================================
if [ "$FROM" -le 5 ] && [ "$TO" -ge 5 ]; then
  head2 "Stage 5: verification"
  if [ "$CONFIRM" -eq 0 ]; then
    plan "verify version, health, asset count, originals and the API"
  else
    FAILED=0
    check() {  # $1 = label, $2 = expected, $3 = actual
      if [ "$2" = "$3" ]; then say "ok       $1: $3"; else say "MISMATCH $1: expected '$2', got '$3'"; FAILED=1; fi
    }
    check "immich version" "3.4.2" "$(server_version || echo unreadable)"
    check "server health" "healthy" "$(health_of immich_server)"
    check "database health" "healthy" "$(health_of immich_postgres)"
    EXTS="$(vector_extensions)"
    case "$EXTS" in *vchord*) say "ok       vector extensions: $EXTS" ;; *) say "MISMATCH vector extensions: '$EXTS' has no vchord"; FAILED=1 ;; esac

    # The number that matters. Compared against the value measured before the
    # upgrade, which the operator must pass in -- this script will not invent a
    # baseline and then congratulate itself for matching it.
    ASSETS="$(psql_q 'select count(*) from asset;' | tr -d '[:space:]')"
    if [ -n "${DOMUM_IMMICH_EXPECT_ASSETS:-}" ]; then
      check "asset count" "$DOMUM_IMMICH_EXPECT_ASSETS" "$ASSETS"
    else
      say "ok       asset count: ${ASSETS:-unreadable}  (no baseline given; export DOMUM_IMMICH_EXPECT_ASSETS to compare)"
    fi

    # An asset row is a database claim. Whether the FILE is there is a different
    # claim, and it is the one that cannot be undone.
    # `-print -quit` rather than `find | head`: head closing the pipe sends
    # find SIGPIPE, which under pipefail reads as a failure, and the question
    # here is only "is there at least one file" -- so stop at the first.
    ORIG="$(docker exec immich_server sh -c 'find /usr/src/app/upload/library -type f -print -quit 2>/dev/null' 2>/dev/null | tr -d '\r')"
    if [ -n "$ORIG" ]; then
      say "ok       originals visible to the container (first file found: $ORIG)"
    else
      say "MISMATCH originals: the container can see NO file under /usr/src/app/upload/library"; FAILED=1
    fi

    say ""
    say "NOT verified by this script, and not claimed:"
    say "  * that a restore of the new backups actually works. The backup after"
    say "    this upgrade is written by a v3 schema; prove it off-host."
    say "  * Smart Search and Face Recognition. They were EMPTY before this"
    say "    upgrade (0 rows in smart_search, face_search, person, asset_face"
    say "    against 26,388 assets, measured 2026-12-15), so there is nothing"
    say "    for the migration to have preserved and nothing here proves ML"
    say "    works. Run those jobs from the admin UI and watch them populate."
    say "  * that every one of the 26,388 originals opens. A find(1) count is"
    say "    not an integrity check."
    [ "$FAILED" -eq 0 ] || abort "stage 5 found mismatches above. The snapshots 'pre-vectorchord' and 'pre-immich-v3' are the rollback points; run --rollback-plan."
    say ""
    say "All checked items passed."
  fi
fi

printf '\n== done ==\n'
if [ "$CONFIRM" -eq 0 ]; then
  say "This was a DRY RUN. Nothing was changed."
  say "Re-run with --confirm, or one stage at a time: --confirm --from=1 --to=1"
else
  say "Stages $FROM..$TO completed. Snapshots are retained; nothing was deleted."
  say "Rollback: $0 --rollback-plan"
fi
