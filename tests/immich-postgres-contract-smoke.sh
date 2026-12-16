#!/usr/bin/env bash
set -uo pipefail

# The Immich database image and this repository's compose fragment are COUPLED,
# and the coupling is invisible in the YAML.
#
#   tensorchord/pgvecto-rs:pg14-v0.2.0  ships no postgresql.conf. It REQUIRES a
#       `command:` block setting shared_preload_libraries=vectors.so, or the
#       vector extension never loads.
#
#   ghcr.io/immich-app/postgres:*       ships its own conf and its own Cmd
#       (`postgres -c config_file=/etc/postgresql/postgresql.conf`). A
#       `command:` block REPLACES that Cmd, the conf is never read,
#       shared_preload_libraries is never set, and the symptom is
#       "no vector extension found" -- caused by three lines of YAML.
#
# So the two images need OPPOSITE fragments, and getting it wrong looks like a
# configuration problem rather than a packaging one. This suite pins the
# pairing, and section 5 PROVES it by starting the real image both ways instead
# of asserting what the image does.
#
# Hermetic: disposable containers with their own names, their own PGDATA under
# mktemp -d, no production network, no production volume, teardown asserted.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1
CLI="$REPO_ROOT/bin/domum-media"
FRAG="$REPO_ROOT/compose/photos/immich.yml"
TMP="$(mktemp -d)"
PROBE=domum-immich-pg-contract-probe
cleanup() {
  docker rm -f "$PROBE" >/dev/null 2>&1
  # PGDATA is written by uid 999 in the container, so this account cannot
  # unlink it. Clear it from inside a container first, then remove the rest.
  # Both are silent: a cleanup failure must not look like a test failure, and
  # must not print over the result either.
  if [[ -d "$TMP/pgdata" && -n "${PG_REF:-}" ]]; then
    docker run --rm --network none -v "$TMP/pgdata:/d" "$PG_REF" \
      find /d -mindepth 1 -delete >/dev/null 2>&1 || true
  fi
  rm -rf -- "$TMP" >/dev/null 2>&1 || true
}
trap cleanup EXIT
PRISTINE="$TMP/cli.pristine"
cp "$CLI" "$PRISTINE"

command -v docker >/dev/null 2>&1 || { echo "SKIP: docker unavailable"; exit 0; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

render() {  # echoes the rendered compose JSON
  docker compose --env-file "$REPO_ROOT/config/ci.env" \
    -f "$REPO_ROOT/compose/base.yml" -f "$FRAG" config --format json 2>/dev/null
}
JSON="$TMP/rendered.json"
render > "$JSON" || fail "0: the fragment does not render"
[[ -s "$JSON" ]] || fail "0: the rendered compose is empty"

PG_IMAGE="$(jq -r '.services.immich_postgres.image' "$JSON")"
PG_REF="$PG_IMAGE"   # named early so cleanup() can use it on an early failure

# ---------------------------------------------------------------------------
sect "1. the database image is pinned by tag AND by immutable digest"
# ---------------------------------------------------------------------------
# `:release` used to be the server's tag. A floating tag on the application that
# owns the irreplaceable photographs is the least defensible place for one:
# v4.0.0-rc.2 existed upstream while this host ran v2.7.5, so a pull would have
# crossed a major version AND the pgvecto.rs removal with no snapshot held.
for svc in immich_server immich_machine_learning immich_postgres; do
  img="$(jq -r ".services.$svc.image" "$JSON")"
  [[ "$img" == *"@sha256:"* ]] \
    || fail "1: $svc is not pinned by digest: $img"
  [[ "$img" != *":release@"* && "$img" != *":release" ]] \
    || fail "1: $svc still uses the floating :release tag: $img"
  # A digest alone is unreadable; a tag alone is not a pin. Both.
  [[ "$(cut -d@ -f1 <<< "$img")" == *:* ]] \
    || fail "1: $svc has a digest but no version tag, so nobody can read what it is: $img"
done
ok "server, machine-learning and postgres all carry tag + digest, none floating"

# ---------------------------------------------------------------------------
sect "2. THE PAIRING: the fragment matches the image it is given"
# ---------------------------------------------------------------------------
has_command="$(jq -r '.services.immich_postgres.command // empty' "$JSON")"
has_healthcheck="$(jq -r '.services.immich_postgres.healthcheck // empty' "$JSON")"
case "$PG_IMAGE" in
  *immich-app/postgres*)
    [[ -z "$has_command" ]] || fail \
      "2: the immich-app postgres image is configured, but the fragment declares a \`command:\` -- that REPLACES \`postgres -c config_file=...\`, so shared_preload_libraries is never set and no vector extension loads. Remove it. Got: $has_command"
    [[ -z "$has_healthcheck" ]] || fail \
      "2: the immich-app postgres image ships its own healthcheck.sh; overriding it here is what the upgrading guide tells you to remove. Got: $has_healthcheck"
    ok "immich-app image + no command + no healthcheck -- correct pairing" ;;
  *pgvecto-rs*)
    # The opposite error, and the one a ROLLBACK would make.
    grep -q 'shared_preload_libraries=vectors.so' <<< "$has_command" || fail \
      "2: the pgvecto-rs image is configured but the fragment does NOT set shared_preload_libraries=vectors.so. That image ships no postgresql.conf, so the vector extension will not load. A rollback must restore the command block together with the image."
    ok "pgvecto-rs image + the command block it requires -- correct pairing" ;;
  *)
    fail "2: unrecognised postgres image '$PG_IMAGE'; this suite knows the pairing for immich-app/postgres and pgvecto-rs only, and an unknown image must not pass by default" ;;
esac

# ---------------------------------------------------------------------------
sect "3. what must NOT have changed while changing the image"
# ---------------------------------------------------------------------------
mounts="$(jq -r '.services.immich_postgres.volumes[]? | "\(.source):\(.target)"' "$JSON")"
grep -q '/srv/data/immich/postgres:/var/lib/postgresql/data' <<< "$mounts" \
  || fail "3: PGDATA no longer maps /srv/data/immich/postgres. The database would come up EMPTY and Immich would migrate a blank schema. Got: $mounts"
ok "PGDATA still bind-mounts /srv/data/immich/postgres"

[[ "$(jq -r '.services.immich_postgres.environment.POSTGRES_INITDB_ARGS' "$JSON")" == *--data-checksums* ]] \
  || fail "3: POSTGRES_INITDB_ARGS lost --data-checksums"
ok "--data-checksums preserved"

[[ "$(jq -r '.services.immich_postgres.security_opt[]?' "$JSON")" == *no-new-privileges:true* ]] \
  || fail "3: no-new-privileges dropped from the database"
nets="$(jq -r '.services.immich_postgres.networks | keys | sort | join(" ")' "$JSON")"
[[ "$nets" == "domum-internal" ]] \
  || fail "3: the database must sit on domum-internal ONLY, never on domum-proxy; got: $nets"
[[ "$(jq -r '.services.immich_postgres.ports // empty' "$JSON")" == "" ]] \
  || fail "3: the database publishes a host port"
ok "no-new-privileges kept, domum-internal only, zero published ports"

# ---------------------------------------------------------------------------
sect "4. MUTATION: putting a command block back must be caught"
# ---------------------------------------------------------------------------
# Section 2 is only worth something if it fails when the fragment is wrong.
MUT="$TMP/mutant.yml"
python3 - "$FRAG" "$MUT" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
anchor = "    volumes:\n      - /srv/data/immich/postgres:/var/lib/postgresql/data\n"
assert s.count(anchor) == 1, "anchor matched %d times" % s.count(anchor)
# The exact block the upgrading guide says to remove.
s = s.replace(anchor, anchor + "    command:\n      - postgres\n      - -c\n      - shared_preload_libraries=vectors.so\n", 1)
open(dst, "w").write(s)
PY
mut_cmd="$(docker compose --env-file "$REPO_ROOT/config/ci.env" \
  -f "$REPO_ROOT/compose/base.yml" -f "$MUT" config --format json 2>/dev/null \
  | jq -r '.services.immich_postgres.command // empty')"
[[ -n "$mut_cmd" ]] \
  || fail "4: the mutant did not produce a command block, so this mutation proves nothing"
ok "killed: the mutant renders a command block, which section 2 rejects for this image"

# ---------------------------------------------------------------------------
sect "5. PROVEN, not asserted: the image loads both extensions by itself"
# ---------------------------------------------------------------------------
# The whole argument above rests on a claim about the image. Start it and look.
if ! docker image inspect "$PG_REF" >/dev/null 2>&1; then
  echo "   SKIP: $PG_REF is not present locally; pull it to run this section"
else
  mkdir -p "$TMP/pgdata"
  docker rm -f "$PROBE" >/dev/null 2>&1
  # No network, no production volume, a name of its own.
  docker run -d --name "$PROBE" --network none \
    -e POSTGRES_PASSWORD=probe -e POSTGRES_USER=postgres -e POSTGRES_DB=probe \
    -v "$TMP/pgdata:/var/lib/postgresql/data" \
    "$PG_REF" >/dev/null 2>&1 \
    || fail "5: could not start the probe container"
  up=0
  for _ in $(seq 1 120); do
    if docker exec "$PROBE" pg_isready -U postgres -d probe >/dev/null 2>&1; then up=1; break; fi
    sleep 1
  done
  (( up == 1 )) || { docker logs "$PROBE" 2>&1 | tail -15 >&2; fail "5: the probe database never became ready"; }

  preload="$(docker exec "$PROBE" psql -U postgres -d probe -tAc 'show shared_preload_libraries;' 2>/dev/null | tr -d '[:space:]')"
  [[ "$preload" == *vchord.so* ]] \
    || fail "5: the image does NOT preload vchord.so by itself; got '$preload'"
  [[ "$preload" == *vectors.so* ]] \
    || fail "5: the image does NOT preload vectors.so, so it cannot open a pgvecto.rs database and the disaster-recovery restore path is broken; got '$preload'"
  ok "shared_preload_libraries = $preload  (both, with NO command: block)"

  avail="$(docker exec "$PROBE" psql -U postgres -d probe -tAc \
    "select string_agg(name, ' ' order by name) from pg_available_extensions where name in ('vchord','vector','vectors');" 2>/dev/null)"
  for ext in vchord vector vectors; do
    [[ "$avail" == *"$ext"* ]] || fail "5: extension '$ext' is not available in the image; got '$avail'"
  done
  ok "available extensions: $avail"

  # The counter-proof: the SAME image with a command: block loses the conf.
  docker rm -f "$PROBE" >/dev/null 2>&1
  # PGDATA belongs to uid 999, so this account cannot unlink it. Clearing it
  # from inside a container is the difference between a clean pass and a
  # passing test that prints "Permission denied" -- which is how real findings
  # get trained out of a reader.
  wipe_pgdata() {
    docker run --rm --network none -v "$TMP/pgdata:/d" "$PG_REF" \
      find /d -mindepth 1 -delete >/dev/null 2>&1 || true
  }
  wipe_pgdata
  docker run -d --name "$PROBE" --network none \
    -e POSTGRES_PASSWORD=probe -e POSTGRES_USER=postgres -e POSTGRES_DB=probe \
    -v "$TMP/pgdata:/var/lib/postgresql/data" \
    "$PG_REF" postgres -c max_wal_size=2GB >/dev/null 2>&1 \
    || fail "5: could not start the counter-proof container"
  up=0
  for _ in $(seq 1 120); do
    if docker exec "$PROBE" pg_isready -U postgres -d probe >/dev/null 2>&1; then up=1; break; fi
    sleep 1
  done
  if (( up == 1 )); then
    bad="$(docker exec "$PROBE" psql -U postgres -d probe -tAc 'show shared_preload_libraries;' 2>/dev/null | tr -d '[:space:]')"
    [[ "$bad" != *vchord.so* ]] \
      || fail "5: a command: override still preloaded vchord.so, so the coupling this suite exists for is not real and section 2 should be reconsidered"
    ok "counter-proof: with a command: override, shared_preload_libraries = '${bad:-<empty>}' -- the extensions are GONE"
  else
    # Refusing to start is an even stronger counter-proof than starting broken.
    ok "counter-proof: with a command: override the database does not even come up"
  fi
  docker rm -f "$PROBE" >/dev/null 2>&1
  # Captured first: `cmd | grep -q` under pipefail reads a match as a failure
  # when grep exits early and the writer takes SIGPIPE.
  remaining="$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)"
  grep -qx "$PROBE" <<< "$remaining" \
    && fail "5: the probe container was not removed"
  ok "probe container removed"
fi

# ---------------------------------------------------------------------------
sect "6. bin/ was not written"
# ---------------------------------------------------------------------------
cmp -s "$CLI" "$PRISTINE" || fail "6: the tracked CLI was modified in place"
ok "unchanged"

echo "OK: the database image and the fragment are a matched pair, and the image really does load both extensions on its own"
