#!/usr/bin/env bash
# `apply` must remove the dynamic files it rendered once their template is gone,
# and must never remove a hand-written one.
#
# Measured 2026-12-18. The Aurral template was deleted when Aurral moved to
# container-label routing, but the RENDERED compose/proxy/traefik/dynamic/
# aurral.yml stayed on the host. Traefik's file provider serves every file in
# that directory, so it kept serving `aurral@file` pointing at a LAN address
# that no longer answers. Every request to the site returned 502 while the
# container was healthy and `wget http://aurral:3001/` from inside traefik
# returned 200 OK. A stale generated file outranked a correct deployment, and
# `apply` reported success throughout because it only ever ADDED to that
# directory.
#
# The dangerous half of the fix is the deletion, so that is what is pinned
# hardest here: middlewares.yml is hand-written and has no template, and
# deleting it would strip securityHeaders from every route on the host.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$ROOT/bin/domum-media"
TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP"' EXIT
fails=0; n=0
ok()  { n=$((n+1)); printf '  ok    %s\n' "$*"; }
bad() { n=$((n+1)); fails=$((fails+1)); printf '  FAIL  %s\n' "$*"; }
sect(){ printf '== %s ==\n' "$*"; }

MARKER="$(grep -m1 "^TRAEFIK_DYNAMIC_MARKER=" "$CLI" | sed "s/^TRAEFIK_DYNAMIC_MARKER='//; s/'$//")"
[[ -n "$MARKER" ]] || { echo "FAIL: no TRAEFIK_DYNAMIC_MARKER in the CLI" >&2; exit 1; }

# Drive the real function, not a copy of its text: a test that asserts on a
# function's TEXT does not prove the function RUNS.
drive() {
  local dir="$1"
  ( set +e
    DOMUM_DIR="$TMP/root"
    ENABLE_TRAEFIK=1
    TRAEFIK_DASHBOARD_HOST="traefik.example.test"
    DOMUM_DOMAIN="example.test"
    DOMUM_LAN_IP="192.0.2.10"
    TRAEFIK_DYNAMIC_MARKER="$MARKER"
    export DOMUM_DIR ENABLE_TRAEFIK TRAEFIK_DASHBOARD_HOST DOMUM_DOMAIN DOMUM_LAN_IP
    cmd_exists() { command -v "$1" >/dev/null 2>&1; }
    die() { echo "DIE: $*"; exit 1; }
    eval "$(awk '/^render_traefik_dynamic\(\) \{/,/^\}/' "$CLI")"
    render_traefik_dynamic 2>&1
  )
}

mkdir -p "$TMP/root/compose/proxy/traefik/dynamic"
DYN="$TMP/root/compose/proxy/traefik/dynamic"

sect "1. a template renders, and the rendered file carries the marker"
cat > "$DYN/live.yml.tmpl" <<'T'
http:
  routers:
    live:
      rule: 'Host(`live.${DOMUM_DOMAIN}`)'
T
out="$(drive "$DYN")"
if [[ -f "$DYN/live.yml" ]]; then ok "live.yml was rendered"; else bad "live.yml was not rendered: $out"; fi
first=""; IFS= read -r first < "$DYN/live.yml" 2>/dev/null || true
[[ "$first" == "$MARKER" ]] && ok "it carries the marker" || bad "no marker on the rendered file: '$first'"
grep -q 'live.example.test' "$DYN/live.yml" 2>/dev/null \
  && ok "the variable was substituted" || bad "the hostname was not substituted"

sect "2. a HAND-WRITTEN file with no template is NOT touched"
# This is the check that matters most. On the real host this file carries the
# securityHeaders middleware that every router references.
cat > "$DYN/middlewares.yml" <<'T'
http:
  middlewares:
    securityHeaders:
      headers:
        frameDeny: true
T
sum_before="$(sha256sum "$DYN/middlewares.yml" | awk '{print $1}')"
out="$(drive "$DYN")"
if [[ -f "$DYN/middlewares.yml" ]]; then
  sum_after="$(sha256sum "$DYN/middlewares.yml" | awk '{print $1}')"
  [[ "$sum_before" == "$sum_after" ]] \
    && ok "middlewares.yml is present and byte-identical" \
    || bad "middlewares.yml was MODIFIED"
else
  bad "middlewares.yml was DELETED -- this would strip security headers from every route"
fi

sect "3. deleting a template removes the file it rendered"
rm -f "$DYN/live.yml.tmpl"
out="$(drive "$DYN")"
if [[ -e "$DYN/live.yml" ]]; then
  bad "live.yml survived its template; Traefik would still serve that router: $out"
else
  ok "live.yml was removed once its template was gone"
fi
grep -q 'Removed orphaned live.yml' <<< "$out" \
  && ok "and it said so, rather than removing it silently" \
  || bad "the removal was not reported: $out"

sect "4. an unmarked orphan is LEFT ALONE, and that is deliberate"
# A file with no template and no marker is something we did not write. The
# aurral.yml on the real host is exactly this -- it was rendered before the
# marker existed -- so it has to be removed by hand once, which is safer than
# teaching apply to delete files it cannot prove it owns.
cat > "$DYN/stranger.yml" <<'T'
http:
  routers:
    stranger:
      rule: 'Host(`stranger.example.test`)'
T
out="$(drive "$DYN")"
[[ -f "$DYN/stranger.yml" ]] \
  && ok "an unmarked file with no template was preserved" \
  || bad "an unmarked file was DELETED; apply must not remove what it cannot prove it wrote"

sect "5. NEGATIVE CONTROL: without the marker check, section 2 would fail"
# Proves section 2 can actually fail, rather than passing because the sweep
# never runs at all.
probe="$TMP/probe"; mkdir -p "$probe"
cp "$DYN/middlewares.yml" "$probe/middlewares.yml"
removed=0
for f in "$probe"/*.yml; do
  [[ -e "$f.tmpl" ]] && continue
  rm -f "$f"; removed=$((removed+1))
done
(( removed == 1 )) \
  && ok "a sweep keyed only on 'no template' does delete middlewares.yml, so the marker is load-bearing" \
  || bad "the negative control removed $removed file(s); it is not exercising the hazard"

sect "6. the sweep does not use the banned pipefail grep pattern"
# Comments are stripped first: the function's own comment NAMES the banned
# pattern in order to explain why it is avoided, and that explanation must not
# be read as code. (This test failed on exactly that the first time it ran.)
body="$(awk '/^render_traefik_dynamic\(\) \{/,/^\}/' "$CLI" | sed 's/#.*//')"
grep -qE 'head -1[^|]*\| *grep -q' <<< "$body" \
  && bad "it pipes head into grep -q; SIGPIPE makes a match read as no-match" \
  || ok "the first line is read directly, not through a pipe into grep -q"

printf '\n%s\n' "$( ((fails==0)) && echo "OK: $n checks passed" || echo "FAILED: $fails of $n" )"
exit $(( fails > 0 ? 1 : 0 ))
