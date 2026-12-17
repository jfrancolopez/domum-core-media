#!/usr/bin/env bash
set -uo pipefail

# The staged Immich v3 upgrade: do the REFUSALS actually fire?
#
# The whole value of operator/domum-media-immich-v3-upgrade.sh is that it will
# not let stage 4 run before stage 3. Immich v3 removed pgvecto.rs, so a v3
# server against a pgvecto.rs database is a server that will not open the
# photographs. If that gate does not fire, the script is worse than no script,
# because it looks like it checked.
#
# Hermetic: the CLI and docker are both replaced by stand-ins under mktemp -d
# that RECORD what they were asked to do and answer whatever state a section
# wants. Nothing here reads or touches production, and the real binary is never
# invoked -- DOMUM_IMMICH_REHEARSAL refuses to run unless DOMUM_IMMICH_CLI
# points away from the installed one.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/operator/domum-media-immich-v3-upgrade.sh"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
[[ -x "$SCRIPT" ]] || fail "0: $SCRIPT is missing or not executable"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/fake-cli" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_CALLS:?}"
case "$1 $2" in
  "config get")
    case "$3" in
      IMMICH_POSTGRES_IMAGE)        echo "${FAKE_PG:-tensorchord/pgvecto-rs:pg14-v0.2.0}" ;;
      IMMICH_SERVER_IMAGE)          echo "${FAKE_SRV:-ghcr.io/immich-app/immich-server:release}" ;;
      IMMICH_MACHINE_LEARNING_IMAGE) echo "${FAKE_ML:-ghcr.io/immich-app/immich-machine-learning:release}" ;;
      *) echo "" ;;
    esac ;;
  "storage path") echo "${FAKE_PATH:-$FAKE_STATE_DIR}" ;;
esac
exit "${FAKE_CLI_RC:-0}"
FAKE
# A docker stand-in. FAKE_EXTS is what the database reports, FAKE_VER what the
# server reports -- the two facts every gate in the script turns on.
cat > "$TMP/bin/docker" <<'FAKEDOCKER'
#!/usr/bin/env bash
case "$1" in
  inspect)
    case "$*" in
      *State.Running*) echo true ;;
      *State.Health*)  echo healthy ;;
      *Config.Image*)  echo "${FAKE_RUNNING_IMAGE:-tensorchord/pgvecto-rs:pg14-v0.2.0}" ;;
      *) echo "" ;;
    esac ;;
  exec)
    case "$*" in
      *pg_extension*)      echo "${FAKE_EXTS:-vectors}" ;;
      *server/version*)    printf '{"major":%s,"minor":%s,"patch":%s}\n' "${FAKE_VER_MAJOR:-2}" "${FAKE_VER_MINOR:-7}" "${FAKE_VER_PATCH:-5}" ;;
      *"count(*) from asset"*) echo "${FAKE_ASSETS:-26388}" ;;
      *find*)              echo "${FAKE_ORIGINALS:-2000}" ;;
      *) echo "" ;;
    esac ;;
  logs) echo "reindex" ;;
  *) echo "" ;;
esac
exit 0
FAKEDOCKER
# jq is real; only the version shape goes through it.
chmod +x "$TMP/bin/fake-cli" "$TMP/bin/docker"

FAKE_STATE_DIR="$TMP/state"; mkdir -p "$FAKE_STATE_DIR"
export FAKE_STATE_DIR

drive() {  # every remaining arg goes to the script; env set by the caller
  FAKE_CALLS="$TMP/calls.txt" \
  DOMUM_IMMICH_REHEARSAL=1 \
  DOMUM_IMMICH_CLI="$TMP/bin/fake-cli" \
  DOMUM_IMMICH_FAKE_SUBVOL="${FAKE_SUBVOL:-0}" \
  PATH="$TMP/bin:$PATH" \
  timeout 120 bash "$SCRIPT" "$@" 2>&1
}
calls()      { cat "$TMP/calls.txt" 2>/dev/null; }
mutations()  { calls | grep -vE '^config get |^capabilities$|^capabilities --has ' || true; }
reset()      { : > "$TMP/calls.txt"; }

# ---------------------------------------------------------------------------
sect "1. the installed binary can never be the rehearsal target"
# ---------------------------------------------------------------------------
out="$(DOMUM_IMMICH_REHEARSAL=1 timeout 60 bash "$SCRIPT" 2>&1)"
grep -q 'still the installed binary' <<< "$out" \
  || fail "1: with DOMUM_IMMICH_CLI unset the rehearsal gate did not refuse: $out"
ok "refuses to rehearse against /usr/local/bin/domum-media"

# ---------------------------------------------------------------------------
sect "2. a DRY RUN executes nothing at all"
# ---------------------------------------------------------------------------
# This section exists because of a real defect in this script's first draft: a
# backtick inside a double-quoted say() string is COMMAND SUBSTITUTION, so the
# dry run executed `domum-media immich upgrade` while printing "nothing is
# executed". Section 6 guards the syntax; this one guards the behaviour.
reset
out="$(drive)"
[[ -z "$(mutations)" ]] \
  || fail "2: the dry run executed: $(mutations)"
grep -q 'DRY RUN' <<< "$out" || fail "2: the dry run did not say it was one"
grep -q 'WOULD:' <<< "$out" || fail "2: the dry run described no actions, so it is not a plan"
ok "no mutation reached the CLI; the run is a plan and says so"

# ---------------------------------------------------------------------------
sect "3. THE GATE: stage 4 refuses a pgvecto.rs database under --confirm"
# ---------------------------------------------------------------------------
# The one property that matters. v3 removed pgvecto.rs.
reset
out="$(FAKE_EXTS='vectors' FAKE_PG='tensorchord/pgvecto-rs:pg14-v0.2.0' \
       drive --confirm --from=4 --to=4)"
grep -q 'ABORT' <<< "$out" \
  || fail "3: stage 4 did NOT abort against a pgvecto.rs database: $out"
grep -qi 'removed pgvecto.rs\|still the pgvecto.rs one' <<< "$out" \
  || fail "3: it aborted but did not say why: $out"
grep -qE 'config set IMMICH_SERVER_IMAGE' <<< "$(calls)" \
  && fail "3: it aborted but had ALREADY repinned the server image first -- the gate must come before the mutation. Calls: $(calls)"
ok "aborts, says why, and mutates nothing first"

# ---------------------------------------------------------------------------
sect "4. stage 4 PROCEEDS once the database is on VectorChord"
# ---------------------------------------------------------------------------
# A gate that always refuses is not a gate.
reset
mkdir -p "$TMP/subvol"
out="$(FAKE_SUBVOL=1 FAKE_EXTS='vchord vector' \
       FAKE_PG='ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf6' \
       drive --confirm --from=4 --to=4)"
grep -q 'WOULD REFUSE.*removed pgvecto.rs' <<< "$out" \
  && fail "4: it still refused with vchord installed, so the gate reads the wrong thing: $out"
grep -q 'config set IMMICH_SERVER_IMAGE.*v3.4.2' <<< "$(calls)" \
  || fail "4: it did not reach the v3.4.2 pin: $out"
ok "with vchord present it plans the v3.4.2 pin"

# ---------------------------------------------------------------------------
sect "5. stage 3 refuses to run against an ALREADY-upgraded server"
# ---------------------------------------------------------------------------
# Out-of-order execution: if someone has already reached v3, v3 cannot perform
# the pgvecto.rs migration and running stage 3 would do nothing useful while
# looking like progress.
reset
out="$(FAKE_VER_MAJOR=3 FAKE_VER_MINOR=4 FAKE_VER_PATCH=2 FAKE_EXTS='vectors' drive --confirm --from=3 --to=3)"
grep -q 'ABORT' <<< "$out" \
  || fail "5: stage 3 did not abort with the server already on v3: $out"
grep -qi 'out of order\|cannot migrate' <<< "$out" \
  || fail "5: it aborted but did not explain the ordering problem: $out"
ok "aborts when the application is already past the version that can migrate"

# ---------------------------------------------------------------------------
sect "6. no backtick inside a double-quoted message"
# ---------------------------------------------------------------------------
# The defect this script actually shipped in its first draft. shellcheck at
# severity=warning did not catch it, and CI's shellcheck step does not reach
# prose, so it is pinned here.
while IFS= read -r line; do
  case "$line" in
    *'`'*) fail "6: a backtick survives inside a quoted message, which bash executes: $line" ;;
  esac
done < <(grep -nE '^\s*(say|abort|gate_abort|plan|head2) "' "$SCRIPT")
ok "every say/abort/plan message is backtick-free"

# ---------------------------------------------------------------------------
sect "6b. EVERY CLI command an operator script invokes actually exists"
# ---------------------------------------------------------------------------
# The defect this section exists for, found by hand after the script was
# already written: its first draft called `storage path`, `storage snapshot`,
# `storage rollback`, `storage snapshots` and `config get`, and the installed
# binary had NONE of them. bash -n passed, shellcheck passed, and the script
# would have died at its first measurement after printing a confident banner.
#
# Scanned across every operator script, not just this one, because the mistake
# is not specific to it.
CLI_REAL="$REPO_ROOT/bin/domum-media"
checked=0
for script in "$REPO_ROOT"/operator/*.sh; do
  while IFS= read -r invocation; do
    [[ -n "$invocation" ]] || continue
    # Drive the real CLI with those words and no others. A command that exists
    # answers with its own usage, a root demand, or does something; one that
    # does NOT exist falls through to the top-level banner.
    out="$(bash "$CLI_REAL" $invocation 2>&1)"
    out="${out%%$'\n'*}"
    case "$out" in
      *"domum-media (domum-core-media)"*)
        fail "6b: $(basename "$script") invokes '$invocation', which the CLI does not dispatch -- it fell through to the top-level usage banner. This is the defect that shipped once already." ;;
    esac
    checked=$((checked + 1))
  done < <(grep -oE '"\$CLI" [a-z][a-z-]*( [a-z][a-z-]*)?' "$script" \
             | sed 's/"\$CLI" //' \
             | grep -vE '^(capabilities|in)$' \
             | sort -u)
done
(( checked > 0 )) || fail "6b: scanned no invocations, so this section proves nothing"
ok "$checked distinct CLI invocation(s) across operator/ all dispatch"

# ---------------------------------------------------------------------------
sect "6c. the capability preflight refuses an older installed CLI"
# ---------------------------------------------------------------------------
# `config-read-write` ships with the current main and the deployed binary does
# not have it (measured: --has returns 2, token unknown). The script must say
# so and stop, not discover it three stages in.
cat > "$TMP/bin/old-cli" <<'OLDCLI'
#!/usr/bin/env bash
if [ "$1" = "capabilities" ]; then
  [ "$2" = "--has" ] || { echo "service-migration"; exit 0; }
  case "$3" in
    config-read-write) exit 2 ;;
    *) exit 0 ;;
  esac
fi
exit 0
OLDCLI
chmod +x "$TMP/bin/old-cli"
out="$(FAKE_CALLS="$TMP/calls.txt" DOMUM_IMMICH_REHEARSAL=1 \
       DOMUM_IMMICH_CLI="$TMP/bin/old-cli" PATH="$TMP/bin:$PATH" \
       timeout 60 bash "$SCRIPT" 2>&1)"
grep -q 'missing' <<< "$out" \
  || fail "6c: the preflight did not refuse a CLI lacking config-read-write: $out"
grep -q 'config-read-write' <<< "$out" \
  || fail "6c: it refused but did not name the missing capability: $out"
grep -qi 'Deploy the current main first' <<< "$out" \
  || fail "6c: it refused but did not say what to do about it: $out"
ok "names the missing capability and what to do, before measuring anything"

# ---------------------------------------------------------------------------
sect "7. the script's digests match the repository's"
# ---------------------------------------------------------------------------
# Two copies of a pin is one pin only while they agree. If the repository moves
# to a new Immich and this script does not, it would silently install the old
# one over the new.
for pair in \
  "SERVER_V3:$REPO_ROOT/bin/domum-media" \
  "ML_V3:$REPO_ROOT/bin/domum-media" \
  "PG_DUAL:$REPO_ROOT/bin/domum-media"; do
  var="${pair%%:*}"; file="${pair#*:}"
  ref="$(sed -n "s/^$var='\\(.*\\)'$/\\1/p" "$SCRIPT")"
  [[ -n "$ref" ]] || fail "7: could not read $var from the script"
  grep -qF -- "$ref" "$file" \
    || fail "7: $var in the operator script is not present in $(basename "$file"): $ref"
done
ok "SERVER_V3, ML_V3 and PG_DUAL all appear in bin/domum-media"

# Every pin carries a readable tag as well as a digest.
while IFS= read -r ref; do
  [[ "$ref" == *"@sha256:"* ]] || fail "7: pin without a digest: $ref"
  [[ "$(cut -d@ -f1 <<< "$ref")" == *:* ]] || fail "7: pin without a version tag: $ref"
done < <(sed -n "s/^\\(SERVER_V2\\|SERVER_V3\\|ML_V2\\|ML_V3\\|PG_DUAL\\)='\\(.*\\)'$/\\2/p" "$SCRIPT")
ok "all five pins carry tag AND digest"

# ---------------------------------------------------------------------------
sect "8. --rollback-plan names all THREE parts"
# ---------------------------------------------------------------------------
# Re-pinning the old image against an already-migrated schema is not a
# rollback, and neither is restoring data under a fragment that does not match
# the image. The plan has to say all three or it teaches a broken recovery.
out="$(drive --rollback-plan)"
grep -qi 'storage rollback\|snapshot'   <<< "$out" || fail "8: the plan does not mention restoring the data: $out"
grep -qi 'checkout'                     <<< "$out" || fail "8: the plan does not mention the checkout revision: $out"
grep -q  'config set IMMICH_SERVER_IMAGE' <<< "$out" || fail "8: the plan does not mention re-pinning the image: $out"
grep -qi 'is not a rollback'            <<< "$out" || fail "8: the plan does not warn that re-pinning alone is not a rollback: $out"
[[ -z "$(mutations)" ]] || fail "8: --rollback-plan mutated something: $(mutations)"
ok "data + revision + image pin, and it says why all three are needed"

# ---------------------------------------------------------------------------
sect "9. MUTATION: removing the stage-4 gate must let the bad case through"
# ---------------------------------------------------------------------------
MUT="$TMP/mutant.sh"
python3 - "$SCRIPT" "$MUT" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
old = '*"$PG_LEGACY_MATCH"*) gate_abort "stage 4 REFUSED'
assert s.count(old) == 1, "anchor matched %d times" % s.count(old)
s = s.replace(old, '*"$PG_LEGACY_MATCH"*) : "stage 4 ALLOWED', 1)
# And the extension gate.
old2 = '*) gate_abort "stage 4 REFUSED: the database is still on'
assert s.count(old2) == 1
s = s.replace(old2, '*) : "stage 4 ALLOWED: the database is still on', 1)
open(dst, "w").write(s)
PY
reset
out="$(FAKE_CALLS="$TMP/calls.txt" DOMUM_IMMICH_REHEARSAL=1 \
       DOMUM_IMMICH_CLI="$TMP/bin/fake-cli" PATH="$TMP/bin:$PATH" \
       DOMUM_IMMICH_FAKE_SUBVOL=1 \
       FAKE_EXTS='vectors' FAKE_PG='tensorchord/pgvecto-rs:pg14-v0.2.0' \
       timeout 120 bash "$MUT" --confirm --from=4 --to=4 2>&1)"
grep -q 'config set IMMICH_SERVER_IMAGE.*v3.4.2' <<< "$(calls)" \
  || fail "9: the mutant did not reach the v3 pin, so section 3 proves nothing about that gate. Output: $out"
ok "killed: without the gates, a pgvecto.rs database is pinned to v3 -- which is the outage"

# ---------------------------------------------------------------------------
sect "10. every command the script runs INSIDE a container exists in that image"
#
# server_version() was written with `wget -qO- ...`. The immich-server image has
# no wget. Every call returned empty, the state report said
# `immich version : unreadable`, and stage 3's version gate -- the gate that
# stops the stages running OUT OF ORDER -- would have refused a host that was
# in exactly the right state. A gate that cannot read its input is not a safety
# mechanism.
#
# Two kinds of check, because each catches what the other cannot:
#   a) the function's BEHAVIOUR with no client at all, driven here, so it runs
#      in CI where no image exists;
#   b) the IMAGES themselves, which is decisive but only where they are pulled.
#      Absent, that is reported UNVERIFIED -- never as a pass.
# ---------------------------------------------------------------------------
FN="$TMP/server_version.sh"
awk '/^server_version\(\) \{/,/^\}/' "$SCRIPT" > "$FN"
[ -s "$FN" ] || fail "10: server_version() could not be extracted from the script"
grep -q 'api/server/version' "$FN" || fail "10: the extracted function does not ask for the version"

# (a1) neither client present -> must FAIL and must SAY SO on stderr. An empty
# string returned successfully would be indistinguishable from a server that
# did not answer, and those are different findings.
out="$(bash -c "
set -uo pipefail
docker() {
  case \"\$*\" in
    *'command -v curl'*|*'command -v wget'*) return 1 ;;
  esac
  return 1
}
jq() { cat; }
source '$FN'
server_version && echo 'RETURNED-SUCCESS'
" 2>&1)"
case "$out" in
  *RETURNED-SUCCESS*) fail "10a: with no HTTP client the function reported success: $out" ;;
esac
case "$out" in
  *"neither curl nor wget"*) : ;;
  *) fail "10a: with no HTTP client the function said nothing about why: '$out'" ;;
esac
ok "no client -> fails, and says it had no way to ask"

# (a2) curl present -> curl is what is used. Proves the function does not fall
# through to the client that is not there.
out="$(bash -c "
set -uo pipefail
docker() {
  case \"\$*\" in
    *'command -v curl'*) return 0 ;;
    *curl*) echo '{\"major\":2,\"minor\":7,\"patch\":5}'; return 0 ;;
  esac
  return 1
}
source '$FN'
server_version
" 2>&1)"
[ "$out" = "2.7.5" ] || fail "10a2: with curl present the version was '$out', not 2.7.5"
ok "curl present -> 2.7.5 read through curl"

# (b) the images themselves.
need_in_image() {  # $1 = image ref, $2... = commands
  local img="$1"; shift
  if ! docker image inspect "$img" >/dev/null 2>&1; then
    ok "UNVERIFIED: ${img##*/} is not present locally; its commands were not checked"
    return 0
  fi
  local missing="" c
  for c in "$@"; do
    docker run --rm --network none --entrypoint sh "$img" -c "command -v $c" >/dev/null 2>&1 \
      || missing="$missing $c"
  done
  [ -z "$missing" ] \
    || fail "10b: ${img##*/} does not provide:$missing -- the script runs these inside it"
  ok "${img##*/} provides: $*"
}
need_in_image "$(sed -n "s/^SERVER_V2='\(.*\)'$/\1/p" "$SCRIPT")" curl find
need_in_image "$(sed -n "s/^SERVER_V3='\(.*\)'$/\1/p" "$SCRIPT")" curl find
need_in_image "$(sed -n "s/^PG_DUAL='\(.*\)'$/\1/p" "$SCRIPT")" psql

echo "OK: the staged upgrade refuses out-of-order execution, plans without acting, and its rollback names all three parts"
