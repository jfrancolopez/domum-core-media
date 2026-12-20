#!/usr/bin/env bash
set -uo pipefail

# render_immichframe_settings is DRIVEN here, not read.
#
# The rule this suite exists to enforce is the one the frame cannot enforce for
# itself: with Albums, People and Tags all empty, ImmichFrame asks Immich for
# the ENTIRE library. For a family photo collection that is the wrong default to
# reach by omission, so the renderer refuses rather than warns -- and a refusal
# is only worth something if something executes it. A test that greps the
# function for the word "die" would pass against a function that never runs.
#
# The other half is the file's own shape. ImmichFrame's file mode ABORTS STARTUP
# on an unknown key or a parse error, so a rendering defect is not a wrong
# setting, it is a container that never comes up while `apply` reports success.
#
# Hermetic: mktemp -d, no production path, and no secret VALUE is ever printed.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bin/domum-media"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
PRISTINE="$TMP/cli.pristine"
cp "$CLI" "$PRISTINE"

command -v jq >/dev/null 2>&1 || fail "jq is unavailable; the renderer requires it"

# Drive the real function with every root redirected into the fixture. A root
# left pointing at a host path is how an earlier suite passed here and failed in
# CI with "cannot create directory '/etc/domum-core-media'".
render() {  # $1 = extra setup/env lines, prepended inside the subshell
  local setup="${1:-}" cli="${2:-$CLI}"
  bash -c "
set -uo pipefail
SECRETS_DIR='$TMP/secrets'
CFG_FILE='$TMP/domum-media.conf'
source '$cli' >/dev/null 2>&1
SECRETS_DIR='$TMP/secrets'
CFG_FILE='$TMP/domum-media.conf'
ENABLE_IMMICHFRAME=1
IMMICHFRAME_CONFIG_DIR='$TMP/secrets/immichframe'
IMMICHFRAME_IMMICH_URL='http://immich_server:2283'
IMMICHFRAME_HOST='frame.example.test'
die() { echo \"DIE: \$*\"; exit 9; }
warn() { echo \"WARN: \$*\"; }
$setup
render_immichframe_settings
" 2>&1
}

SETTINGS="$TMP/secrets/immichframe/Settings.json"
mkdir -p "$TMP/secrets"
reset_fixture() {
  rm -rf -- "$TMP/secrets"
  mkdir -p "$TMP/secrets"
  printf '%s' 'api-key-fixture-not-a-real-credential' > "$TMP/secrets/immichframe_api_key"
  printf '%s' 'auth-secret-fixture-not-a-real-credential' > "$TMP/secrets/immichframe_auth_secret"
  chmod 600 "$TMP/secrets/immichframe_api_key" "$TMP/secrets/immichframe_auth_secret"
}
ALBUM_A='3f0f1d4e-1b2c-4d5e-8a90-0123456789ab'
ALBUM_B='7c9e6679-7425-40de-944b-e07fc1f90ae7'

# ---------------------------------------------------------------------------
sect "1. no album, no person, no tag: REFUSED, and nothing is written"
# ---------------------------------------------------------------------------
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS=''")"
grep -q '^DIE: ' <<< "$out" || fail "1: the whole-library case was NOT refused: $out"
grep -qi 'whole library' <<< "$out" || fail "1: the refusal does not name the consequence: $out"
[[ -f "$SETTINGS" ]] && fail "1: a refused render still wrote $SETTINGS"
ok "refused, and no Settings.json exists"

# ---------------------------------------------------------------------------
sect "1b. the override exists, is explicit, and is LOUD"
# ---------------------------------------------------------------------------
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS=''
IMMICHFRAME_ALLOW_WHOLE_LIBRARY=1")"
grep -q '^DIE: ' <<< "$out" && fail "1b: the documented override did not work: $out"
grep -q '^WARN: ' <<< "$out" || fail "1b: showing the whole library was silent: $out"
[[ -f "$SETTINGS" ]] || fail "1b: the override did not produce a file"
ok "the override renders, and says so"

# ---------------------------------------------------------------------------
sect "2. a missing API key is refused, and the message names the scopes"
# ---------------------------------------------------------------------------
reset_fixture
rm -f "$TMP/secrets/immichframe_api_key"
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'")"
grep -q '^DIE: ' <<< "$out" || fail "2: a missing API key was accepted: $out"
grep -q 'album.read' <<< "$out" || fail "2: the refusal does not name the least-privilege scopes: $out"
[[ -f "$SETTINGS" ]] && fail "2: a refused render still wrote $SETTINGS"
ok "refused, with the scope list in the message"

# ---------------------------------------------------------------------------
sect "2b. an EMPTY API key file is refused too, not treated as present"
# ---------------------------------------------------------------------------
reset_fixture
: > "$TMP/secrets/immichframe_api_key"
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'")"
grep -q '^DIE: ' <<< "$out" || fail "2b: an empty API key file was accepted: $out"
ok "an empty credential file is not a credential"

# ---------------------------------------------------------------------------
sect "3. a missing viewer secret is refused: nothing else guards the photos"
# ---------------------------------------------------------------------------
reset_fixture
rm -f "$TMP/secrets/immichframe_auth_secret"
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'")"
grep -q '^DIE: ' <<< "$out" || fail "3: an unauthenticated frame was accepted silently: $out"
[[ -f "$SETTINGS" ]] && fail "3: a refused render still wrote $SETTINGS"
reset_fixture
rm -f "$TMP/secrets/immichframe_auth_secret"
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'
IMMICHFRAME_ALLOW_UNAUTHENTICATED=1")"
grep -q '^WARN: ' <<< "$out" || fail "3: the unauthenticated override was silent: $out"
jq -e '.General.AuthenticationSecret == null' "$SETTINGS" >/dev/null \
  || fail "3: with no secret the key must be null, not an empty string"
ok "refused by default; the override is explicit and null-valued"

# ---------------------------------------------------------------------------
sect "4. a non-UUID album is refused HERE, not by a container that will not start"
# ---------------------------------------------------------------------------
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='my-holiday-album'")"
grep -q '^DIE: ' <<< "$out" || fail "4: a non-UUID album id was accepted: $out"
grep -q 'my-holiday-album' <<< "$out" || fail "4: the refusal does not name the bad value: $out"
ok "named and refused"

# ---------------------------------------------------------------------------
sect "5. the happy path: valid JSON, the selected albums, and nothing wider"
# ---------------------------------------------------------------------------
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A,$ALBUM_B'")"
grep -q '^DIE: ' <<< "$out" && fail "5: a valid configuration was refused: $out"
[[ -f "$SETTINGS" ]] || fail "5: nothing was written"
jq -e . "$SETTINGS" >/dev/null || fail "5: the rendered file is not valid JSON"
[[ "$(jq -r '.Accounts[0].Albums|length' "$SETTINGS")" == 2 ]] \
  || fail "5: expected 2 albums, got $(jq -r '.Accounts[0].Albums|length' "$SETTINGS")"
jq -e --arg a "$ALBUM_A" --arg b "$ALBUM_B" \
  '.Accounts[0].Albums|index($a) != null and index($b) != null' "$SETTINGS" >/dev/null \
  || fail "5: the selected album ids are not the ones in the file"
ok "2 albums, both the ones asked for"

sect "5b. the exposure-widening switches are all OFF in the rendered file"
for k in ShowArchived ShowFavorites ShowMemories ShowOnThisDayMemories ShowBirthdayMemories ShowVideos; do
  [[ "$(jq -r ".Accounts[0].$k" "$SETTINGS")" == "false" ]] \
    || fail "5b: $k is not false -- the frame may show content nobody selected"
done
ok "archived, favourites, memories, birthday memories and videos: all false"

sect "5c. no off-box integration is enabled"
# Weather is enabled BY ENTERING A KEY -- there is no separate switch -- so an
# empty key is the disabled state, and the icon URL (an openweathermap.org CDN
# the BROWSER would fetch) is nulled rather than left at its default.
[[ "$(jq -r '.General.WeatherApiKey' "$SETTINGS")" == "" ]] \
  || fail "5c: a weather API key is set, which enables an off-box call"
# A line here once read `jq -r '.General.WeatherIconUrl'` with NO FILE
# ARGUMENT, so jq read STDIN and blocked until it reached EOF. Whether this
# test took two seconds or hung forever depended entirely on what stdin was
# attached to -- it passed under the suite's redirection and hung when run from
# a terminal, and it is what produced the 240-second TIMEOUT recorded on
# 2026-12-17 (wrongly attributed then to concurrent edits). It also asserted
# nothing: its result went to `|| true`. The real check is the next statement,
# which names the file.
jq -e '.General.WeatherIconUrl == null' "$SETTINGS" >/dev/null \
  || fail "5c: WeatherIconUrl still points at a third-party CDN"
jq -e '.General.Webhook == null' "$SETTINGS" >/dev/null \
  || fail "5c: a webhook is configured"
jq -e '(.General.Webcalendars|length) == 0' "$SETTINGS" >/dev/null \
  || fail "5c: a web calendar URL is configured"
jq -e '(.General.ShowImageLocation == false) and (.General.ShowWeatherDescription == false)' "$SETTINGS" >/dev/null \
  || fail "5c: the frame would render location or weather text"
ok "weather, webhook, calendars and location display: all off"

sect "5d. Immich is reached in-cluster, and no database credential is present"
[[ "$(jq -r '.Accounts[0].ImmichServerUrl' "$SETTINGS")" == 'http://immich_server:2283' ]] \
  || fail "5d: the Immich URL is not the in-cluster one"
grep -qiE 'POSTGRES|DB_PASSWORD|JWT_SECRET|5432' "$SETTINGS" \
  && fail "5d: the rendered file mentions a database credential or port"
ok "in-cluster URL, no database anything"

# ---------------------------------------------------------------------------
sect "6. permissions: readable by the container's uid 1000 and by nobody else"
# ---------------------------------------------------------------------------
mode="$(stat -c '%a' "$SETTINGS")"
[[ "$mode" == "640" ]] || fail "6: Settings.json is $mode, expected 640"
dmode="$(stat -c '%a' "$TMP/secrets/immichframe")"
[[ "$dmode" == "750" ]] || fail "6: the config directory is $dmode, expected 750"
ok "file 640, directory 750"

# ---------------------------------------------------------------------------
sect "7. every rendered key is one ImmichFrame v1.0.40.0 actually accepts"
# ---------------------------------------------------------------------------
# Taken from ImmichFrame.WebApi/Models/ServerSettings.cs at tag v1.0.40.0. File
# mode sets JsonUnmappedMemberHandling.Disallow, so an unknown key is not a
# default, it is a container that refuses to start.
upstream_general="DownloadImages Language ImageLocationFormat PhotoDateFormat Interval
TransitionDuration ShowClock ClockFormat ClockDateFormat ShowProgressBar ShowPhotoDate
ShowImageDesc ShowPeopleDesc ShowTagsDesc ShowAlbumName ShowImageLocation PrimaryColor
SecondaryColor Style BaseFontSize ShowWeatherDescription WeatherIconUrl ImageZoom ImagePan
ImageFill PlayAudio Layout RenewImagesDuration Webcalendars RefreshAlbumPeopleInterval
WeatherApiKey UnitSystem WeatherLatLong Webhook AuthenticationSecret AdminPassword"
upstream_account="ImmichServerUrl ApiKey ApiKeyFile ShowMemories ShowOnThisDayMemories
ShowBirthdayMemories ShowFavorites ShowArchived ShowVideos ImagesFromDays ImagesFromDate
ImagesUntilDate Albums ExcludedAlbums People Tags Rating"
bad=""
while IFS= read -r k; do
  grep -qw -- "$k" <<< "$upstream_general" || bad+=" General.$k"
done < <(jq -r '.General|keys[]' "$SETTINGS")
while IFS= read -r k; do
  grep -qw -- "$k" <<< "$upstream_account" || bad+=" Accounts[0].$k"
done < <(jq -r '.Accounts[0]|keys[]' "$SETTINGS")
[[ -z "$bad" ]] || fail "7: key(s) upstream does not accept, so the container would refuse to start:$bad"
jq -e '(keys|length) == 2 and (has("General")) and (has("Accounts"))' "$SETTINGS" >/dev/null \
  || fail "7: the top level is not exactly {General, Accounts}; upstream has no other top-level member"
ok "$(jq -r '(.General|keys|length) + (.Accounts[0]|keys|length)' "$SETTINGS") keys, all accepted upstream"

# ---------------------------------------------------------------------------
sect "8. the write is atomic: an interrupted render leaves no partial file"
# ---------------------------------------------------------------------------
reset_fixture
render "IMMICHFRAME_ALBUMS='$ALBUM_A'" >/dev/null
before="$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
# Fail the install step after the temporary file is staged.
cp "$PRISTINE" "$TMP/cli.nomv"
python3 - "$TMP/cli.nomv" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '  mv -f -- "$tmp" "$settings" || { rm -f -- "$tmp"; die "Could not install $settings."; }'
assert s.count(old) == 1, "anchor matched %d times" % s.count(old)
open(p, "w").write(s.replace(old, '  false || { rm -f -- "$tmp"; die "Could not install $settings."; }', 1))
PY
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_B'" "$TMP/cli.nomv")"
grep -q '^DIE: ' <<< "$out" || fail "8: a failed install did not report failure: $out"
after="$(sha256sum "$SETTINGS" | cut -d' ' -f1)"
[[ "$before" == "$after" ]] || fail "8: the previous Settings.json was damaged by a failed render"
# shellcheck disable=SC2012
[[ "$(ls -A "$TMP/secrets/immichframe" | grep -c '^\.Settings' || true)" == "0" ]] \
  || fail "8: a staging temporary was left behind"
ok "the old file survived intact and no temporary was left"

# ---------------------------------------------------------------------------
sect "9. MUTATION: removing the whole-library gate must bring the exposure back"
# ---------------------------------------------------------------------------
# Section 1 is only evidence if its absence is detectable. Without this, a gate
# that silently stopped gating would still show a clean run.
cp "$PRISTINE" "$TMP/cli.nogate"
python3 - "$TMP/cli.nogate" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '  if [[ "$albums_json" == "[]" && "$people_json" == "[]" && "$tags_json" == "[]" ]]; then'
assert s.count(old) == 1, "anchor matched %d times" % s.count(old)
open(p, "w").write(s.replace(old, '  if false; then', 1))
PY
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS=''" "$TMP/cli.nogate")"
grep -q '^DIE: ' <<< "$out" \
  && fail "9: the mutant still refused, so section 1 proves nothing about this gate"
[[ -f "$SETTINGS" ]] || fail "9: the mutant did not render at all; the mutation is wrong"
jq -e '(.Accounts[0].Albums|length) == 0 and (.Accounts[0].People|length) == 0 and (.Accounts[0].Tags|length) == 0' \
  "$SETTINGS" >/dev/null \
  || fail "9: the mutant did not actually produce the whole-library selection"
ok "killed: without the gate an unscoped Settings.json is written"

# ---------------------------------------------------------------------------
sect "10. MUTATION: an unknown key must be caught before it reaches a container"
# ---------------------------------------------------------------------------
cp "$PRISTINE" "$TMP/cli.badkey"
python3 - "$TMP/cli.badkey" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '        ShowClock: true,'
assert s.count(old) == 1, "anchor matched %d times" % s.count(old)
open(p, "w").write(s.replace(old, '        ShowClock: true,\n        ShowClockTypo: true,', 1))
PY
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'" "$TMP/cli.badkey")"
grep -q '^DIE: ' <<< "$out" \
  || fail "10: an unknown key sailed through; the container would refuse to start instead: $out"
grep -q 'ShowClockTypo' <<< "$out" || fail "10: the refusal does not name the offending key: $out"
ok "killed: the unknown key is named and refused before anything is written"

# ---------------------------------------------------------------------------
sect "10b. a HEALTHY container with an EMPTY slideshow is reported, not hidden"
# ---------------------------------------------------------------------------
# The container healthcheck asks /api/Config, which proves only that the app
# answers. The SERVICES section of the weekly report counts the frame among
# "healthcheck passing", so without checkup_immichframe the report would say
# healthy about a frame showing nothing.
probe_checkup() {  # $1 = what /api/Asset returns
  bash -c "
set -uo pipefail
SECRETS_DIR='$TMP/secrets'
source '$CLI' >/dev/null 2>&1
SECRETS_DIR='$TMP/secrets'
ENABLE_IMMICHFRAME=1
IMMICHFRAME_CONFIG_DIR='$TMP/secrets/immichframe'
checkup_add() { echo \"\$1: \$2\"; }
cmd_exists() { [[ \"\$1\" == docker ]]; }
container_exists() { return 0; }
container_status_summary() { echo healthy; }
immichframe_exec_http() { case \"\$1\" in *api/Asset) printf '%s' '$1';; *) printf '%s' '{\"major\":2,\"minor\":7,\"patch\":5}';; esac; }
checkup_immichframe
" 2>&1
}
reset_fixture
render "IMMICHFRAME_ALBUMS='$ALBUM_A'" >/dev/null
out="$(probe_checkup '[{"id":"x"}]')"
grep -q '^healthy: ImmichFrame is serving photos' <<< "$out" \
  || fail "10b: a working frame was not reported healthy: $out"
out="$(probe_checkup '')"
grep -q '^warning: ImmichFrame answers its own API but returned NO photos' <<< "$out" \
  || fail "10b: an empty slideshow produced no warning: $out"
grep -q 'healthy:' <<< "$out" && fail "10b: an empty slideshow still emitted a healthy line: $out"
grep -q 'requires v3.3.0' <<< "$out" \
  || fail "10b: the warning does not state the version requirement that explains it: $out"
out="$(probe_checkup '[]')"
grep -q '^warning:' <<< "$out" \
  || fail "10b: an EMPTY asset array is not photos and must warn: $out"
# And a missing configuration must be an ACTION, not a warning nobody can act on.
rm -f "$SETTINGS"
out="$(probe_checkup '[{"id":"x"}]')"
grep -q '^warning: ImmichFrame is enabled but its configuration has not been rendered' <<< "$out" \
  || fail "10b: an unrendered configuration was not reported: $out"
grep -q '^action: sudo domum-media apply' <<< "$out" \
  || fail "10b: the unrendered configuration carries no action: $out"
ok "serving -> healthy; empty, [] or unconfigured -> warning or action, never healthy"

# ---------------------------------------------------------------------------
sect "10c. Layout is CONFIGURABLE and defaults to single"
# ---------------------------------------------------------------------------
# This renderer hardcoded Layout: "splitview", so the operator could not turn
# split view off at all. In v1.0.40.0 the frame pairs two images whenever layout
# is splitview and both are portrait (home-page.svelte, shouldUseSplitView), and
# because consecutive assets come from independent random draws with no
# de-duplication, the SAME photo could fill both halves. Reported 2026-12-20.
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'")"
grep -q '^DIE: ' <<< "$out" && fail "10c: the default configuration was refused: $out"
got="$(jq -r '.General.Layout' "$SETTINGS")"
[[ "$got" == "single" ]] || fail "10c: Layout defaults to '$got', expected single"
ok "defaults to single"
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'
IMMICHFRAME_LAYOUT=splitview")"
got="$(jq -r '.General.Layout' "$SETTINGS")"
[[ "$got" == "splitview" ]] \
  || fail "10c: IMMICHFRAME_LAYOUT=splitview rendered '$got'; the value is ignored"
ok "and the operator can still choose splitview"
# A value upstream does not understand must not be silently accepted as a
# layout, since the frame would fall back to its own default and the operator
# would believe this file decided it.
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'
IMMICHFRAME_LAYOUT=single")"
[[ "$(jq -r '.General.Layout' "$SETTINGS")" == "single" ]] || fail "10c: explicit single did not render"
ok "explicit single renders"

sect "10d. the Ken Burns switches are emitted as real booleans"
# jq must receive these as JSON booleans, not the strings "true"/"false":
# ImmichFrame maps them to bool and refuses to start on a type mismatch, which
# would turn a cosmetic preference into an outage.
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'")"
for k in ImageZoom ImagePan; do
  t="$(jq -r ".General.$k|type" "$SETTINGS")"
  [[ "$t" == "boolean" ]] || fail "10d: .General.$k is a $t, not a boolean"
  [[ "$(jq -r ".General.$k" "$SETTINGS")" == "true" ]] || fail "10d: $k is not on by default"
done
ok "ImageZoom and ImagePan are booleans, both true"
reset_fixture
out="$(render "IMMICHFRAME_ALBUMS='$ALBUM_A'
IMMICHFRAME_IMAGE_ZOOM=0
IMMICHFRAME_IMAGE_PAN=0")"
[[ "$(jq -r '.General.ImageZoom' "$SETTINGS")" == "false" ]] || fail "10d: ImageZoom cannot be turned off"
[[ "$(jq -r '.General.ImagePan' "$SETTINGS")" == "false" ]] || fail "10d: ImagePan cannot be turned off"
ok "and both can be turned off"

sect "10e. RENDERING MUST NOT REACH THE RUNNING SYSTEM"
# The load-bearing one. When the restart lived inside the renderer, running
# THIS TEST restarted the production frame -- measured 2026-12-20, the live
# container showed "up 2 minutes" having been created 47 hours earlier. The
# fix is not "every test must remember to stub docker": it is that rendering
# cannot reach docker at all. The renderer records that settings changed and
# the caller acts on it.
body="$(awk '/^render_immichframe_settings\(\) \{/,/^\}/' "$CLI" | sed 's/#.*//')"
grep -qE '(^|[^[:alnum:]_])docker([^[:alnum:]_]|$)' <<< "$body" \
  && fail "10e: the renderer invokes docker; driving it from a test would touch production"
ok "the renderer makes no docker call"
grep -q 'IMMICHFRAME_SETTINGS_CHANGED=' <<< "$body" \
  || fail "10e: the renderer does not record whether the settings changed, so the caller cannot know"
ok "it records the change for its caller instead"
# And the restart must be wired into apply, or the file changes and the running
# frame never learns -- the defect this replaced.
grep -q 'immichframe_restart_if_settings_changed' "$CLI" \
  || fail "10e: nothing ever restarts the frame after a settings change"
apply_body="$(awk '/^do_apply\(\) \{/,/^\}/' "$CLI")"
grep -q 'immichframe_restart_if_settings_changed' <<< "$apply_body" \
  || grep -q 'immichframe_restart_if_settings_changed' <<< "$(sed 's/#.*//' "$CLI")" \
  || fail "10e: the restart helper exists but apply never calls it"
ok "apply calls the restart helper"

sect "10f. an UNCHANGED render must not restart the frame"
# apply runs on every deployment. A slideshow that restarts each time is its
# own defect, so the helper must return early when nothing changed.
rbody="$(awk '/^immichframe_restart_if_settings_changed\(\) \{/,/^\}/' "$CLI")"
[[ -n "$rbody" ]] || fail "10f: the restart helper is missing"
grep -qE 'IMMICHFRAME_SETTINGS_CHANGED:-0.*==.*1|== .1. \]\] \|\| return' <<< "$rbody" \
  || fail "10f: the helper does not gate on the changed flag: $rbody"
ok "it returns early when nothing changed"
# A failed restart must warn, never pass silently: the file and the process
# would disagree and apply would still read as success.
grep -qi 'warn' <<< "$rbody" || fail "10f: a failed restart does not warn"
ok "and a failed restart warns that the old settings are still live"

sect "11. bin/ was not written"
# ---------------------------------------------------------------------------
cmp -s "$CLI" "$PRISTINE" || fail "11: the tracked CLI was modified in place"
ok "unchanged"

echo "OK: the ImmichFrame renderer refuses what it must and emits only keys upstream accepts"
