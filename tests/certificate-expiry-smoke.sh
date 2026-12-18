#!/usr/bin/env bash
set -uo pipefail

# Certificate expiry was measured by nothing.
#
# Nine routes share one ACME account and one resolver. If renewal stops, every
# one of them breaks at the same moment, and the first symptom an operator gets
# is a browser error. `checkup_container_dns` exists because stale container DNS
# once blocked issuance AND renewal -- but a cause is not the measurement, and
# nothing read the certificate itself.
#
# Two halves, tested two ways:
#
#   tls_cert_verdict  is PURE -- no network, no clock, no files -- so every
#                     branch is driven here, including the ones a live probe
#                     cannot reach (expired, untrusted, Traefik's default).
#   tls_probe_host    speaks to a real `openssl s_server` with a certificate
#                     generated for the purpose, so the parsing and the day
#                     arithmetic are proven against openssl's actual output
#                     rather than against a fixture someone typed.
#
# Hermetic: mktemp -d, a loopback port, a throwaway CA. No production path and
# no production certificate is read.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bin/domum-media"
TMP="$(mktemp -d)"
cleanup() { [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf -- "$TMP"; }
trap cleanup EXIT
PRISTINE="$TMP/cli.pristine"
cp "$CLI" "$PRISTINE"

command -v openssl >/dev/null 2>&1 || fail "openssl is unavailable"

drive() {  # $1 = body, $2 = cli
  bash -c "
set -uo pipefail
source '${2:-$CLI}' >/dev/null 2>&1
die() { echo \"DIE: \$*\"; exit 9; }
$1
" 2>&1
}

# ---------------------------------------------------------------------------
sect "1. tls_cert_verdict: every branch, driven"
# ---------------------------------------------------------------------------
v() { drive "tls_cert_verdict $1"; }

out="$(v "60 0 'CN=photos.example.test'")"
[[ "$out" == healthy\|* ]] || fail "1: 60 days, trusted, should be healthy: $out"
ok "60 days trusted           -> ${out%%|*}"

out="$(v "21 0 'CN=photos.example.test'")"
[[ "$out" == healthy\|* ]] || fail "1: 21 days is the boundary and must still be healthy: $out"
out="$(v "20 0 'CN=photos.example.test'")"
[[ "$out" == warning\|* ]] || fail "1: 20 days should warn -- renewal happens at 30: $out"
grep -q 'failed at least once' <<< "$out" \
  || fail "1: the warning must say renewal has already failed, not just that expiry is near: $out"
ok "21/20 day boundary        -> healthy / warning, and the warning is about RENEWAL"

out="$(v "7 0 'CN=photos.example.test'")"
[[ "$out" == warning\|* ]] || fail "1: 7 days is the boundary of warning: $out"
out="$(v "6 0 'CN=photos.example.test'")"
[[ "$out" == critical\|* ]] || fail "1: 6 days should be critical: $out"
ok "7/6 day boundary          -> warning / critical"

out="$(v "-3 0 'CN=photos.example.test'")"
[[ "$out" == critical\|* ]] || fail "1: an expired certificate must be critical: $out"
grep -q 'EXPIRED 3 day' <<< "$out" || fail "1: the expired message does not say how long: $out"
ok "expired 3 days ago        -> critical, and says how long"

# Untrusted is critical even when the dates are fine: that is the "works with
# -k" state, which is not working.
out="$(v "60 18 'CN=photos.example.test'")"
[[ "$out" == critical\|* ]] || fail "1: an UNTRUSTED certificate with 60 days left must be critical: $out"
grep -q 'without -k' <<< "$out" || fail "1: the untrusted message should name the symptom: $out"
ok "60 days but untrusted     -> critical"

# Traefik's default is detected BY NAME, because it is a distinct failure: it
# means no router matched the hostname, or issuance never happened.
out="$(v "364 18 'CN=TRAEFIK DEFAULT CERT'")"
[[ "$out" == critical\|* ]] || fail "1: Traefik's default certificate must be critical: $out"
grep -q 'no router matches' <<< "$out" \
  || fail "1: the default-certificate message must name the likely cause: $out"
ok "TRAEFIK DEFAULT CERT      -> critical, and names why"

out="$(v "'' 0 'CN=photos.example.test'")"
[[ "$out" == warning\|* ]] || fail "1: an unreadable expiry must be UNKNOWN, never healthy: $out"
grep -q 'UNKNOWN' <<< "$out" || fail "1: an unreadable expiry must SAY unknown: $out"
ok "unreadable expiry         -> warning, stated as UNKNOWN"

# ---------------------------------------------------------------------------
sect "1b. the issuer is NOT allow-listed"
# ---------------------------------------------------------------------------
# Let's Encrypt's intermediate common name is YR1/YR2 today and was R3/E1
# before. A list of acceptable issuers goes stale and then condemns a valid
# certificate, so trust must come from openssl's verdict.
#
# Scoped to the two FUNCTIONS, with comments stripped. The string "Let's
# Encrypt" legitimately appears elsewhere in the CLI -- a configure prompt and
# a rate-limit warning -- and flagging those would make this assertion useless
# and then switched off.
cert_fn_src() {  # $1 = function name
  sed -n "/^$1() {/,/^}/p" "$CLI" | sed 's/#.*//'
}
for fn in tls_cert_verdict tls_probe_host; do
  body="$(cert_fn_src "$fn")"
  [[ -n "$body" ]] || fail "1b: could not extract $fn, so this assertion has no subject"
  for issuer in "Let's Encrypt" 'YR1' 'YR2' 'ISRG' 'R3' 'E1'; do
    grep -qF -- "$issuer" <<< "$body" \
      && fail "1b: $fn matches the issuer name '$issuer'; an issuer allow-list goes stale by construction"
  done
done
# And the positive half: trust IS decided by openssl's verification code.
grep -q 'Verify return code' <<< "$(cert_fn_src tls_probe_host)" \
  || fail "1b: tls_probe_host does not read openssl's verification code, so trust is decided by nothing"
ok "neither function names an issuer; trust comes from openssl's verification code"

# ---------------------------------------------------------------------------
sect "2. tls_probe_host against a real openssl s_server"
# ---------------------------------------------------------------------------
HOSTNAME_UNDER_TEST="frame.test.invalid"
# A throwaway CA, so the certificate can be genuinely TRUSTED and the
# "valid and trusted" path is reachable without a public CA.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/ca.key" -out "$TMP/ca.crt" \
  -days 3650 -subj "/CN=domum-test-ca" >/dev/null 2>&1 || fail "2: could not build the fixture CA"
openssl req -newkey rsa:2048 -nodes -keyout "$TMP/srv.key" -out "$TMP/srv.csr" \
  -subj "/CN=$HOSTNAME_UNDER_TEST" >/dev/null 2>&1 || fail "2: could not build the CSR"
printf 'subjectAltName=DNS:%s\n' "$HOSTNAME_UNDER_TEST" > "$TMP/ext"
openssl x509 -req -in "$TMP/srv.csr" -CA "$TMP/ca.crt" -CAkey "$TMP/ca.key" \
  -CAcreateserial -days 45 -extfile "$TMP/ext" -out "$TMP/srv.crt" >/dev/null 2>&1 \
  || fail "2: could not sign the fixture certificate"

PORT=$(( 20000 + RANDOM % 10000 ))
openssl s_server -accept "$PORT" -naccept 8 -cert "$TMP/srv.crt" -key "$TMP/srv.key" \
  -quiet >/dev/null 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 100); do
  (exec 3<>/dev/tcp/127.0.0.1/"$PORT") 2>/dev/null && break
  sleep 0.1
done

measured="$(drive "
DOMUM_TLS_PROBE_ADDR='127.0.0.1:$PORT'
DOMUM_TLS_PROBE_CAFILE='$TMP/ca.crt'
tls_probe_host '$HOSTNAME_UNDER_TEST'")"
[[ "$measured" == *"|"*"|"* ]] || fail "2: the probe returned nothing usable: $measured"
days="${measured%%|$'\n'*}"; days="${measured%%|*}"
verify="$(cut -d'|' -f2 <<< "$measured")"
subject="${measured#*|*|}"
[[ "$days" =~ ^[0-9]+$ ]] || fail "2: days is not a number: '$days' (from $measured)"
# Signed for 45 days; allow the one-day rounding the integer division can cost.
(( days >= 43 && days <= 45 )) || fail "2: expected ~44-45 days, got $days"
[[ "$verify" == "0" ]] || fail "2: the fixture CA was supplied, so verification should be 0, got '$verify'"
grep -q "$HOSTNAME_UNDER_TEST" <<< "$subject" || fail "2: the subject is not the fixture's: $subject"
ok "parsed $days days, verify=$verify, subject matches"

verdict="$(drive "tls_cert_verdict '$days' '$verify' '$subject'")"
[[ "$verdict" == healthy\|* ]] || fail "2: a 45-day trusted certificate should be healthy: $verdict"
ok "and the classifier calls it healthy end to end"

# ---------------------------------------------------------------------------
sect "2b. WITHOUT the fixture CA the same certificate is UNTRUSTED"
# ---------------------------------------------------------------------------
# This is the control: it proves the verification code is really being read,
# not defaulted to 0.
measured2="$(drive "
DOMUM_TLS_PROBE_ADDR='127.0.0.1:$PORT'
tls_probe_host '$HOSTNAME_UNDER_TEST'")"
verify2="$(cut -d'|' -f2 <<< "$measured2")"
[[ "$verify2" != "0" ]] \
  || fail "2b: the same certificate verified as trusted with no CA supplied, so the code is not being read"
verdict2="$(drive "tls_cert_verdict '${measured2%%|*}' '$verify2' '${measured2#*|*|}'")"
[[ "$verdict2" == critical\|* ]] \
  || fail "2b: an untrusted certificate must be critical, got: $verdict2"
ok "verify=$verify2 -> critical"

# ---------------------------------------------------------------------------
sect "3. nothing listening is UNKNOWN, and never healthy"
# ---------------------------------------------------------------------------
DEAD=$(( 20000 + RANDOM % 10000 ))
out="$(drive "
DOMUM_TLS_PROBE_ADDR='127.0.0.1:$DEAD'
if tls_probe_host 'frame.test.invalid'; then echo PROBE_OK; else echo PROBE_FAILED; fi")"
grep -q 'PROBE_FAILED' <<< "$out" \
  || fail "3: the probe reported success against a closed port: $out"
ok "a closed port makes the probe fail, so the caller reports UNKNOWN"

# ---------------------------------------------------------------------------
sect "4. one host list, shared by the doctor and the certificate check"
# ---------------------------------------------------------------------------
# The same drift that made `doctor` print `status.` instead of `status-media.`
# would otherwise be reintroduced by a second copy of the list.
out="$(drive "
DOMUM_DOMAIN='example.test'
TRAEFIK_DASHBOARD_HOST='traefik-media.example.test'
ENABLE_IMMICH=1; ENABLE_UPTIME_KUMA=1; ENABLE_IMMICHFRAME=1
IMMICHFRAME_HOST='frame.example.test'
managed_route_hosts")"
grep -q '^immich|photos.example.test$' <<< "$out" || fail "4: immich is missing from the list: $out"
grep -q '^uptime-kuma|status-media.example.test$' <<< "$out" \
  || fail "4: uptime-kuma is missing or spelled 'status.': $out"
grep -q '^immichframe|frame.example.test$' <<< "$out" || fail "4: immichframe is missing: $out"
grep -q '^dashboard|traefik-media.example.test$' <<< "$out" || fail "4: the dashboard is missing: $out"
# A disabled service must not appear: the check would then report UNKNOWN for a
# hostname nothing routes, which is noise dressed as a finding.
grep -q 'jellyfin' <<< "$out" && fail "4: a DISABLED service is in the list: $out"
ok "$(grep -c . <<< "$out") host(s), disabled services excluded"
# This asserted exactly NINE `hosts+=(` statements. That is not the property it
# means. The property is that every append lives in ONE function, so a second
# copy of the list cannot drift the way `status.` did; the number of SERVICES is
# incidental and rises whenever one is added. It broke on 2026-12-18 when aurral
# became the tenth -- a correct change failing a correct check, the same
# stale-topology-invariant family as `calibre-web:unprotected`, validate.sh's
# `-eq 11` container count, and route-hostnames-smoke's "at least 3 literals".
#
# So it is derived now: count the appends in the whole file and the appends
# inside managed_route_hosts, and require them to be equal. Adding a service
# changes both and still passes; moving one append out of the function, or
# starting a second list anywhere, makes them differ and fails. A lower bound
# keeps it from passing vacuously if the pattern itself ever stops matching.
src_nc="$(sed 's/#.*//' "$CLI")"
all_app="$(grep -c 'hosts+=(' <<< "$src_nc" || true)"
fn_app="$(awk '/^managed_route_hosts\(\) \{/,/^\}/' <<< "$src_nc" | grep -c 'hosts+=(' || true)"
(( all_app >= 2 )) || fail "4: found only $all_app host-list append(s); the pattern is stale"
(( fn_app == all_app )) \
  || fail "4: $(( all_app - fn_app )) of $all_app host-list append(s) are OUTSIDE managed_route_hosts, which is the drift this consolidates"
ok "all $all_app appends are inside the single managed_route_hosts function"
ok "built in exactly one place"

# ---------------------------------------------------------------------------
sect "5. MUTATION: a check that cannot fail is indistinguishable from a pass"
# ---------------------------------------------------------------------------
cp "$PRISTINE" "$TMP/cli.nocheck"
python3 - "$TMP/cli.nocheck" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "  if (( days < 7 )); then"
assert s.count(old) == 1, "anchor matched %d times" % s.count(old)
open(p, "w").write(s.replace(old, "  if false; then", 1))
PY
out="$(drive "tls_cert_verdict 1 0 'CN=photos.example.test'" "$TMP/cli.nocheck")"
[[ "$out" == critical\|* ]] \
  && fail "5: the mutant still called 1 day critical, so section 1 proves nothing about that branch"
ok "killed: without the 7-day branch, a certificate expiring tomorrow stops being critical"

# ---------------------------------------------------------------------------
sect "6. checkup_certificates says UNKNOWN when it cannot measure"
# ---------------------------------------------------------------------------
# The rule this enforces: a failed monitoring component must not be able to
# produce a healthy report.
out="$(drive "
CHECKUP_HEALTHY=(); CHECKUP_WARNINGS=(); CHECKUP_ACTIONS=(); CHECKUP_CRITICAL=(); CHECKUP_ADVICE=()
checkup_add() { echo \"\$1: \$2\"; }
cmd_exists() { [[ \"\$1\" != openssl ]]; }
ENABLE_TRAEFIK=1
checkup_certificates")"
grep -q '^warning: Certificate expiry is UNKNOWN' <<< "$out" \
  || fail "6: a missing openssl did not produce an UNKNOWN warning: $out"
grep -qi '^healthy' <<< "$out" \
  && fail "6: a check that could not run still emitted a healthy line: $out"
ok "no openssl -> one warning, no healthy line"

# ---------------------------------------------------------------------------
sect "7. bin/ was not written"
# ---------------------------------------------------------------------------
cmp -s "$CLI" "$PRISTINE" || fail "7: the tracked CLI was modified in place"
ok "unchanged"

echo "OK: certificate expiry, trust and Traefik's default certificate are all measured and classified"
