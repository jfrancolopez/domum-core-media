#!/usr/bin/env bash
# archive_image_to_file: an archive that is already there, for the same image,
# is REUSED when it can be proven intact -- and is never overwritten, never
# deleted, and never bound into recovery metadata when it cannot.
#
# Why this test exists. The archive's filename is keyed on the image ID, so a
# file already at that path IS this image. The old code refused unconditionally.
# Measured 2026-12-16: stage 3 and stage 4 of the Immich v3 upgrade both archive
# the same v2.7.5 server image; stage 4 hit that refusal and aborted with
# "could not create a pre-upgrade recovery point" -- denying a recovery point
# immediately before a major-version upgrade, which is the worst possible moment
# to be denied one. The fix must not become "overwrite whatever is there": the
# reuse is allowed ONLY against a recomputed checksum, and section 3 kills the
# mutation that drops that comparison.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO/bin/domum-media"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f "$CLI" ]] || fail "bin/domum-media not found at $CLI"

# The function under test, lifted verbatim, with the three helpers it calls
# replaced by observable stubs. Lifting rather than sourcing keeps the harness
# from running 15k lines of unrelated startup.
FN="$TMP/fn.sh"
awk '/^archive_image_to_file\(\) \{/,/^\}/' "$CLI" > "$FN"
grep -q 'archive_image_to_file()' "$FN" || fail "could not extract archive_image_to_file from $CLI"
grep -q '^}' "$FN"                      || fail "extraction of archive_image_to_file is not a complete function"

# A harness that provides the stubs, then the function, then runs one case.
# docker is a stub whose behaviour each case chooses; every invocation of it is
# recorded, so "did it try to re-save the image?" is a measurement, not a guess.
harness() {  # $1 = docker stub body
  cat > "$TMP/run.sh" <<HARNESS
set -uo pipefail
warn() { echo "WARN: \$*" >&2; }
migrate_stage() { echo "STAGE[\$1] \$2"; }
first_error_line() { head -n 1 "\$1" 2>/dev/null; }
docker() { echo "docker \$*" >> "$TMP/docker.calls"; $1; }
HARNESS
  cat "$FN" >> "$TMP/run.sh"
  echo 'archive_image_to_file "$1" "$2"' >> "$TMP/run.sh"
}

run() {  # $1 = image id, $2 = dest ; echoes output, returns the function's status
  : > "$TMP/docker.calls"
  bash "$TMP/run.sh" "$1" "$2" 2>&1
}

IMG="sha256:c15bff75068effb03f4355997d03dc7e0fc58720c2b54ad6f7f10d1bc57efaa5"

# ---------------------------------------------------------------- 1
# Nothing there yet: the archive is written and a checksum is recorded beside it.
echo "== 1: a fresh archive is created and checksummed =="
harness 'case "$1" in
  "image") return 0 ;;
  "save")  printf "IMAGE-BYTES" > "$4"; return 0 ;;
esac
return 0'
D="$TMP/a/immich-${IMG#sha256:}.tar"
out="$(run "$IMG" "$D")" || fail "1: a fresh archive should succeed; got: $out"
[[ -f "$D" ]]        || fail "1: the archive was not created"
[[ -f "$D.sha256" ]] || fail "1: no checksum was recorded beside the archive"
want="$(tr -d '[:space:]' < "$D.sha256")"
have="$(sha256sum "$D" | awk '{print $1}')"
[[ "$want" == "$have" ]] || fail "1: the recorded checksum does not describe the file"
grep -q "docker save" "$TMP/docker.calls" || fail "1: docker save was never called"
echo "   ok -- created, and the recorded checksum matches the bytes"

# ---------------------------------------------------------------- 2
# The same image again, intact: reused. docker is made to FAIL on every call, so
# a pass here proves the function never needed it -- the whole point of reuse.
echo "== 2: an intact archive for the same image is reused, without docker =="
harness 'return 1'
out="$(run "$IMG" "$D")" || fail "2: an intact existing archive must be reused, not refused; got: $out"
grep -qi "reusing" <<< "$out" || fail "2: the reuse was not reported: $out"
grep -qi "verified" <<< "$out" || fail "2: reuse must say it VERIFIED, not merely that a file exists: $out"
[[ ! -s "$TMP/docker.calls" ]] || fail "2: docker was invoked during a reuse: $(cat "$TMP/docker.calls")"
[[ "$(cat "$D")" == "IMAGE-BYTES" ]] || fail "2: the existing archive was modified"
echo "   ok -- reused, docker untouched, bytes unchanged"

# ---------------------------------------------------------------- 3
# Corrupt: the file no longer matches its recorded checksum. This must FAIL,
# must not overwrite, and must not delete. An unprovable archive bound into a
# recovery point is worse than no archive, because it reads as recoverable.
echo "== 3: an archive that does not verify is refused, kept, and not overwritten =="
printf 'TRUNCATED' > "$D"
harness 'case "$1" in
  "image") return 0 ;;
  "save")  printf "OVERWRITTEN" > "$4"; return 0 ;;
esac
return 0'
set +e
out="$(run "$IMG" "$D")"; rc=$?
set -e
(( rc != 0 )) || fail "3: a non-verifying archive must not report success: $out"
grep -qi "does NOT verify" <<< "$out" || fail "3: the failure does not say the checksum did not verify: $out"
[[ -f "$D" ]] || fail "3: the unverified archive was DELETED; it must be preserved for inspection"
[[ "$(cat "$D")" == "TRUNCATED" ]] || fail "3: the unverified archive was overwritten"
[[ ! -s "$TMP/docker.calls" ]] || fail "3: docker ran despite the refusal: $(cat "$TMP/docker.calls")"
echo "   ok -- refused, preserved, not overwritten"

# ---------------------------------------------------------------- 4
# No checksum recorded at all: unprovable, so the same refusal. "No evidence"
# must never read as "verified".
echo "== 4: an archive with no recorded checksum is refused, not assumed good =="
rm -f "$D.sha256"
set +e
out="$(run "$IMG" "$D")"; rc=$?
set -e
(( rc != 0 )) || fail "4: an archive with no recorded checksum must not report success: $out"
[[ "$(cat "$D")" == "TRUNCATED" ]] || fail "4: the archive was overwritten"
echo "   ok -- missing evidence is not success"

# ---------------------------------------------------------------- 5
# Mutation: drop the checksum comparison so any existing file is reused. Section
# 3 must then fail. A guard no test can kill is a comment.
echo "== 5: mutation -- reuse without the checksum comparison must break section 3 =="
MUT="$TMP/mutant.sh"
sed 's/\[\[ -n "\$want_sum" && -n "\$have_sum" && "\$want_sum" == "\$have_sum" \]\]/true/' "$FN" > "$MUT"
if cmp -s "$FN" "$MUT"; then fail "5: the mutation changed nothing -- the guard is not where this test thinks"; fi
cat > "$TMP/run.sh" <<HARNESS
set -uo pipefail
warn() { echo "WARN: \$*" >&2; }
migrate_stage() { echo "STAGE[\$1] \$2"; }
first_error_line() { head -n 1 "\$1" 2>/dev/null; }
docker() { echo "docker \$*" >> "$TMP/docker.calls"; return 1; }
HARNESS
cat "$MUT" >> "$TMP/run.sh"
echo 'archive_image_to_file "$1" "$2"' >> "$TMP/run.sh"
set +e
out="$(run "$IMG" "$D")"; rc=$?
set -e
(( rc == 0 )) || fail "5: the mutation did not take effect -- it still refused: $out"
echo "   ok -- the mutant reuses an unverifiable archive, so the guard is load-bearing"

# ---------------------------------------------------------------- 6
# The weaker duplicate is gone. The volume recovery point used to carry its own
# "image already archived" branch that accepted any file of the right name and
# read its checksum with `|| true`, binding an EMPTY sha256 on a truncated file.
echo "== 6: the unverified duplicate branch no longer exists =="
if grep -n 'image already archived at' "$CLI"; then
  fail "6: the unverified 'image already archived' branch is still present"
fi
if grep -n 'arch_sha="\$(cat "\$arch.sha256" 2>/dev/null || true)"' "$CLI"; then
  fail "6: a recovery point can still bind an empty archive checksum"
fi
echo "   ok -- one verified path, used by both callers"

# ---------------------------------------------------------------- 7
# Both callers still treat a failure as fatal: a recovery point must not be
# reported complete when its image could not be archived.
echo "== 7: both callers still abort when the archive cannot be made =="
n="$(grep -c 'if ! archive_image_to_file "\$img" "\$arch"; then' "$CLI" || true)"
[[ "$n" == "2" ]] || fail "7: expected 2 guarded call sites, found $n"
grep -q 'die "Could not archive \$img. The dumps exist but no metadata was bound."' "$CLI" \
  || fail "7: the volume recovery point no longer aborts on an archive failure"
grep -q 'die "Could not archive \$img. The snapshot exists but no metadata was bound."' "$CLI" \
  || fail "7: the pre-upgrade recovery point no longer aborts on an archive failure"
echo "   ok -- both call sites still die rather than bind unproven metadata"

echo "OK: image archive reuse is proven, conditional on verification, and the mutation is killed"
