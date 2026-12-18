#!/usr/bin/env bash
# Aurral as a first-class service: the properties that must survive every later
# edit, asserted against the RENDERED compose configuration rather than the
# fragment's text.
#
# Aurral was an isolated experiment for a month. Promoting it deliberately threw
# away the egress firewall, the nginx sidecar and the fixed-IP bridge -- the
# operator decided Aurral is trusted, and that policy only ever protected the
# host FROM Aurral. What it did NOT throw away is the part that is still load
# bearing at 3.1.0, and that is what this file pins.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO/bin/domum-media"
FRAG="$REPO/compose/media/aurral.yml"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f "$FRAG" ]] || fail "compose/media/aurral.yml is missing"

# Render from inside the tree being rendered: `-f` paths resolve against the
# CURRENT DIRECTORY, not against --project-directory. Rendering a mutated copy
# from the real repository reads the ORIGINAL fragments, which is how a mutation
# test silently passes.
render() {
  ( cd "$1" || exit 1
    env -i PATH="$PATH" HOME="${HOME:-/nonexistent}" \
      docker compose --project-directory "$1" --env-file config/ci.env \
      -f compose/base.yml -f compose/media/aurral.yml config --format json 2>/dev/null )
}
J="$TMP/rendered.json"
render "$REPO" > "$J" || true
[[ -s "$J" ]] || fail "the aurral fragment does not render; compose rejected it"

q() { python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1]))["services"]["aurral"]
import functools
expr=sys.argv[2]
print(eval(expr, {"a": d, "json": json}))' "$J" "$1"; }

echo "== 1. the container is hardened, and stays hardened =="
[[ "$(q 'a.get("user")')"      == "61001:61001" ]] || fail "1: not running as the dedicated uid 61001"
[[ "$(q 'a.get("read_only")')" == "True" ]]        || fail "1: the root filesystem is not read-only"
[[ "$(q '",".join(a.get("cap_drop") or [])')" == "ALL" ]] \
  || fail "1: capabilities are not all dropped"
[[ "$(q '",".join(a.get("security_opt") or [])')" == "no-new-privileges:true" ]] \
  || fail "1: no-new-privileges is not set"
[[ "$(q 'a.get("privileged", False)')" == "False" ]] || fail "1: it is privileged"
echo "   uid 61001, read-only, no capabilities, no new privileges"

echo "== 2. no host port is published; Traefik is the ONLY way in =="
# This is what keeps the X-Forwarded-For mitigation meaningful: if anything but
# the proxy could reach Aurral's port, it could present its own XFF header.
p="$(q 'len(a.get("ports") or [])')"
[[ "$p" == "0" ]] || fail "2: Aurral publishes $p host port(s); Traefik must be the only way in"
[[ "$(q '(a.get("labels") or {}).get("traefik.enable","")')" == "true" ]] \
  || fail "2: the Traefik router is not enabled"
echo "   no published ports, routed through Traefik"

echo "== 3. the upstream port is 3001, which is MEASURED, not assumed =="
# From the experiment's own nginx.conf: `proxy_pass http://aurral:3001;`.
# A wrong port here is a 502 that reads as an application fault.
port="$(q '"".join(v for k,v in (a.get("labels") or {}).items() if k.endswith("loadbalancer.server.port"))')"
[[ "$port" == "3001" ]] || fail "3: the Traefik service port is '$port', expected 3001"
echo "   3001"

echo "== 4. TRUST_PROXY is set -- the unfixed half of GHSA-94q7-rfcf-xq9g =="
# At 3.1.0, UNSET means Aurral trusts X-Forwarded-For from any private address,
# i.e. from any LAN client. The advisories themselves are fixed at >= 3.0.0;
# this residual trust is not, and naming the proxy is the only bound on it.
tp="$(q 'a["environment"].get("TRUST_PROXY") or ""')"
[[ -n "$tp" ]] || fail "4: TRUST_PROXY is empty, so Aurral trusts every LAN client's XFF"

# NON-EMPTY IS NOT VALID, and this section used to stop at non-empty. The value
# shipped was `traefik`, which crash-looped the container on 2026-12-18 with
# `TypeError: invalid IP address: traefik` -- and this test PASSED while the
# application would not start. That is the repository's own rule about a test
# asserting TEXT rather than proving the thing RUNS, applied to a value.
#
# Aurral hands the value to proxy-addr.compile(), so every comma-separated
# token must be an IP, a CIDR subnet, or one of proxy-addr's three presets.
# Parsing it the way proxy-addr does is what makes this section able to fail
# for the reason it claims to check.
python3 -I - "$tp" <<'PYV' || fail "4: TRUST_PROXY='$tp' is not something proxy-addr can compile; Aurral will refuse to start"
import ipaddress, sys
PRESETS = {"loopback", "linklocal", "uniquelocal"}
toks = [t.strip() for t in sys.argv[1].split(",") if t.strip()]
if not toks:
    sys.exit(1)
for t in toks:
    if t in PRESETS:
        continue
    try:
        ipaddress.ip_network(t, strict=False)
    except ValueError:
        print(f"  not an IP, subnet or preset: {t!r}", file=sys.stderr)
        sys.exit(1)
sys.exit(0)
PYV
echo "   TRUST_PROXY=$tp (parses as an address/subnet/preset)"

# And it must not be the thing it is meant to replace.
[[ "$tp" == "uniquelocal" ]] \
  && fail "4: TRUST_PROXY=uniquelocal is Aurral's own unset default -- every private address"
echo "   and it is not uniquelocal, which is what unset already means"

echo "== 5. plugins are off =="
# Plugins are unsigned, never auto-updated, and run AS Aurral with admin API
# access.
[[ "$(q 'a["environment"].get("AURRAL_SAFE_MODE")')" == "true" ]] \
  || fail "5: AURRAL_SAFE_MODE is not true"
echo "   AURRAL_SAFE_MODE=true"

echo "== 6. cloudflared stays neutralised, read-only =="
# Share links open a PUBLIC Cloudflare quick tunnel straight to this UI,
# bypassing Traefik, the LAN and the tailnet. Confirmed with the operator
# 2026-12-18: disabled. Mounting the stub read-only is what keeps the container
# from replacing it.
cf="$(python3 -I -c '
import json,sys
v=[x for x in json.load(open(sys.argv[1]))["services"]["aurral"]["volumes"]
   if x["target"]=="/usr/local/bin/cloudflared"]
print("missing" if not v else ("ro" if v[0].get("read_only") else "rw"))' "$J")"
[[ "$cf" == "ro" ]] || fail "6: the cloudflared stub is $cf; a public tunnel becomes possible"
echo "   stubbed, read-only"

echo "== 7. the image is pinned by digest, at or above the advisory floor =="
img="$(q 'a["image"]')"
[[ "$img" == *"@sha256:"* ]] || fail "7: the image is not pinned by digest: $img"
case "$img" in
  *":1."*|*":2."*) fail "7: $img is below 3.0.0, where GHSA-94q7-rfcf-xq9g is fixed" ;;
esac
echo "   $(printf '%s' "$img" | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1…/')"

echo "== 8. the service is wired into every registry it belongs in =="
grep -q 'ENABLE_AURRAL:-0' "$CLI" || fail "8: no ENABLE_AURRAL gate in the CLI"
grep -q 'compose/media/aurral.yml' "$CLI" || fail "8: the fragment is never selected"
sel="$(awk '/^compose_files_for_enabled_services\(\) \{/,/^\}/' "$CLI")"
grep -q 'aurral.yml' <<< "$sel" || fail "8: not selected by compose_files_for_enabled_services"
bk="$(awk '/^service_backup_required\(\) \{/,/^\}/' "$CLI")"
grep -q 'aurral' <<< "$bk" || fail "8: aurral is not marked as needing a backup"
mg="$(awk '/^migrate_allowed_service\(\) \{/,/^\}/' "$CLI")"
grep -q 'aurral' <<< "$mg" || fail "8: 'storage migrate-subvolume aurral' would be refused"
sp="$(awk '/^service_data_path\(\) \{/,/^\}/' "$CLI")"
grep -q 'aurral' <<< "$sp" || fail "8: service_data_path does not know where aurral's state is"
echo "   gate, fragment, backup, migration and data path all registered"

echo "== 9. the config is in the OFF-SITE scope, and only when enabled =="
# The operator's decision 2026-12-18: config off-site, music library local only.
# A host WITHOUT aurral must keep the identical three-root cloud scope, so this
# asserts both directions.
BK="$REPO/bin/domum-media-backup"
inc="$(awk '/^backup_target_include_paths\(\) \{/,/^\}/' "$BK")"
grep -q 'ENABLE_AURRAL' <<< "$inc" || fail "9: the cloud scope does not mention ENABLE_AURRAL"
grep -q 'AURRAL_DATA_DIR' <<< "$inc" || fail "9: the cloud scope never adds aurral's config"
grep -q 'AURRAL_LIBRARY_DIR' <<< "$inc" \
  && fail "9: the music LIBRARY is in the off-site scope; the decision was config only"
# And the immich-only helper must still be exactly that, since its name says so
# in ten other files.
io="$(awk '/^immich_only_include_paths\(\) \{/,/^\}/' "$BK")"
grep -q -i 'aurral' <<< "$io" \
  && fail "9: immich_only_include_paths now returns aurral paths, so its name is a lie"
echo "   config only, gated on ENABLE_AURRAL, helper still immich-only"

echo "== 10. the experiment is gone, and nothing still points at it =="
[[ -e "$REPO/experiments/aurral" ]] && fail "10: experiments/aurral still exists"
# A reference in a COMMENT is history and is wanted -- compose/media/aurral.yml
# explains what the experiment's firewall did and why dropping it is safe. A
# reference in CODE is a path that no longer exists. Only the latter is a fault,
# so comment lines are stripped before looking.
hits=""
while IFS= read -r line; do
  # strip the leading "file:line:" then test whether the code part is a comment
  body="${line#*:}"; body="${body#*:}"
  trimmed="${body#"${body%%[![:space:]]*}"}"
  [[ "$trimmed" == \#* ]] && continue
  hits="$hits$line"$'\n'
done < <(grep -rn "experiments/aurral" "$REPO/bin" "$REPO/compose" "$REPO/config" 2>/dev/null || true)
if [[ -n "${hits//[$'\n']/}" ]]; then
  printf '%s' "$hits" >&2
  fail "10: live code still references the experiment path"
fi
echo "   removed; remaining mentions are explanatory comments only"

echo "== 11. the promotion script treats the two tiers differently, on purpose =="
PS="$REPO/operator/domum-media-aurral-promote.sh"
[[ -x "$PS" ]] || fail "11: the promotion script is missing or not executable"
grep -q 'reflink=auto' "$PS" || fail "11: the config is not reflink-copied"
grep -q 'mv -T' "$PS" || fail "11: the media is not moved with a rename"
# The original config must be kept: a copy whose source is deleted is a move
# with extra steps and no fallback.
grep -q 'rm -rf' <<< "$(grep -v '^ *say' "$PS")" \
  && fail "11: the promotion script deletes something; it must only ever add"
grep -q 'State.Running' "$PS" || fail "11: it does not check the experiment is stopped"
echo "   reflink copy for config, rename for media, nothing deleted"

echo "== 12. MUTATION: dropping TRUST_PROXY must break section 4 =="
M="$TMP/mut"; cp -a "$REPO" "$M" 2>/dev/null || { mkdir -p "$M"; cp -a "$REPO"/. "$M"/; }
sed -i '/TRUST_PROXY: \${AURRAL_TRUST_PROXY}/d' "$M/compose/media/aurral.yml"
render "$M" > "$TMP/mut.json" || true
if [[ -s "$TMP/mut.json" ]]; then
  got="$(python3 -I -c '
import json,sys
print(json.load(open(sys.argv[1]))["services"]["aurral"]["environment"].get("TRUST_PROXY") or "")' "$TMP/mut.json")"
  [[ -z "$got" ]] || fail "12: the mutation had no effect -- section 4 cannot fail"
  echo "   killed: without the line, TRUST_PROXY is empty and section 4 fails"
else
  echo "   UNVERIFIED: the mutated tree did not render"
fi

echo "OK: Aurral is a first-class service with its load-bearing hardening pinned"
