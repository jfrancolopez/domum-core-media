#!/usr/bin/env bash
set -uo pipefail

# checkup_immich_ml, driven through every state it can report.
#
# The defect it exists for ran for three weeks in production with every
# container healthy: Immich could not resolve its model server's hostname, so
# 26,272 smartSearch and 26,272 faceDetection jobs failed at DNS while
# immich_machine_learning answered its own healthcheck and nothing reported a
# thing. So the assertions here are mostly about what must NOT be said: an
# unreachable model server must never leave a healthy line behind, and an
# unmeasurable one must be UNKNOWN rather than either verdict.
#
# Hermetic: docker is a shell function, so nothing here touches a container.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO_ROOT/bin/domum-media"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
[[ -x "$CLI" ]] || fail "missing $CLI"
cp -a "$CLI" "$TMP/pristine"

# $1 = getent verdict (ok|nxdomain), $2 = log text, $3 = extra env lines,
# $4 = container running (true|false), $5 = docker present (yes|no)
probe() {
  bash -c "
set -uo pipefail
source '$CLI' >/dev/null 2>&1
ENABLE_IMMICH=1
checkup_add() { echo \"\$1: \$2\"; }
cmd_exists() { [[ '$5' == yes && \"\$1\" == docker ]]; }
docker() {
  case \"\$1 \$2\" in
    'inspect -f')
      case \"\$3\" in
        *State.Running*) printf '%s\n' '$4'; return 0 ;;
        *Config.Env*)    printf '%s' '$3_ENVOUT'; return 0 ;;
      esac ;;
    'exec immich_server') [[ '$1' == ok ]]; return ;;
    'logs --tail')        printf '%s' '$2'; return 0 ;;
  esac
  return 1
}
checkup_immich_ml
" 2>&1
}

# The Config.Env branch needs real output, so it is injected by a second stub
# layer rather than squeezed into the case above.
probe_env() {  # $1 = getent verdict, $2 = log text, $3 = env output
  bash -c "
set -uo pipefail
source '$CLI' >/dev/null 2>&1
ENABLE_IMMICH=1
checkup_add() { echo \"\$1: \$2\"; }
cmd_exists() { [[ \"\$1\" == docker ]]; }
docker() {
  case \"\$1\" in
    inspect)
      case \"\$*\" in
        *State.Running*) printf 'true\n'; return 0 ;;
        *Config.Env*)    printf '%s\n' '$3'; return 0 ;;
      esac ;;
    exec) [[ '$1' == ok ]]; return ;;
    logs) printf '%s\n' '$2'; return 0 ;;
  esac
  return 1
}
checkup_immich_ml
" 2>&1
}

HEALTHY_LOG='[Nest] 7 - 12/16/2026 LOG [Api:MachineLearningRepository] Machine learning server became healthy (http://immich_machine_learning:3003).'
UNHEALTHY_LOG='[Nest] 7 - 12/16/2026 LOG [Api:MachineLearningRepository] Machine learning server became unhealthy (http://immich-machine-learning:3003).'
ENV_OK='IMMICH_MACHINE_LEARNING_URL=http://immich_machine_learning:3003'

# ---------------------------------------------------------------------------
sect "1. reachable and the application agrees -> healthy, no critical"
# ---------------------------------------------------------------------------
out="$(probe_env ok "$HEALTHY_LOG" "$ENV_OK")"
grep -q '^healthy: .*hostname (immich_machine_learning) resolves' <<< "$out" \
  || fail "1: resolution was not reported healthy: $out"
grep -q '^healthy: Immich reports its model server reachable' <<< "$out" \
  || fail "1: the application's own verdict was not reported: $out"
grep -q '^critical:' <<< "$out" && fail "1: a working model server produced a critical: $out"
ok "two healthy lines, no critical"

# ---------------------------------------------------------------------------
sect "2. the hostname does not resolve -> critical, action, and NO healthy"
#
# This is the production defect exactly.
# ---------------------------------------------------------------------------
out="$(probe_env nxdomain "$UNHEALTHY_LOG" 'IMMICH_MACHINE_LEARNING_URL=http://immich-machine-learning:3003')"
grep -q '^critical: Immich cannot resolve its own model server' <<< "$out" \
  || fail "2: an unresolvable model server produced no critical: $out"
grep -q 'immich-machine-learning' <<< "$out" \
  || fail "2: the critical does not name the host that failed: $out"
grep -q '^action: sudo domum-media apply' <<< "$out" \
  || fail "2: the critical carries no action: $out"
grep -q '^healthy: .*resolves' <<< "$out" \
  && fail "2: an unresolvable host still produced a healthy resolution line: $out"
ok "critical names the host, carries an action, claims nothing healthy"

# ---------------------------------------------------------------------------
sect "3. resolvable but the application says unhealthy -> still critical"
#
# DNS resolving is not the same as the model server being reached. A check that
# stopped at resolution would report healthy here.
# ---------------------------------------------------------------------------
out="$(probe_env ok "$UNHEALTHY_LOG" "$ENV_OK")"
grep -q '^critical: Immich itself reports its model server UNHEALTHY' <<< "$out" \
  || fail "3: the application's own unhealthy verdict was not raised: $out"
grep -q '^healthy: Immich reports' <<< "$out" \
  && fail "3: both verdicts were emitted at once: $out"
ok "resolution healthy, application verdict critical -- reported separately"

# ---------------------------------------------------------------------------
sect "4. the NEWEST transition decides, not the first"
# ---------------------------------------------------------------------------
out="$(probe_env ok "$(printf '%s\n%s' "$UNHEALTHY_LOG" "$HEALTHY_LOG")" "$ENV_OK")"
grep -q '^healthy: Immich reports its model server reachable' <<< "$out" \
  || fail "4: recovered -> healthy was not reported: $out"
grep -q '^critical: Immich itself reports' <<< "$out" \
  && fail "4: an OLD unhealthy transition was treated as current: $out"
out="$(probe_env ok "$(printf '%s\n%s' "$HEALTHY_LOG" "$UNHEALTHY_LOG")" "$ENV_OK")"
grep -q '^critical: Immich itself reports its model server UNHEALTHY' <<< "$out" \
  || fail "4: a NEW unhealthy transition after a healthy one was missed: $out"
ok "last transition wins in both directions"

# ---------------------------------------------------------------------------
sect "5. no transition logged -> UNKNOWN, never a healthy claim"
# ---------------------------------------------------------------------------
out="$(probe_env ok 'nothing relevant here' "$ENV_OK")"
grep -q 'logged no model-server health transition' <<< "$out" \
  || fail "5: an absent verdict was not reported as unknown: $out"
grep -q '^healthy: Immich reports' <<< "$out" \
  && fail "5: an absent verdict was reported as healthy: $out"
ok "absence is UNKNOWN"

# ---------------------------------------------------------------------------
sect "6. with no override, Immich's OWN hyphenated default is what is probed"
#
# An empty variable does not mean "no model server"; it means Immich uses its
# built-in default. The check must measure that same URL or it would report a
# default deployment as unconfigured.
# ---------------------------------------------------------------------------
out="$(probe_env nxdomain "$UNHEALTHY_LOG" 'SOMETHING_ELSE=1')"
grep -q "immich-machine-learning" <<< "$out" \
  || fail "6: with no override the upstream default was not the host probed: $out"
ok "falls back to http://immich-machine-learning:3003, as Immich does"

# ---------------------------------------------------------------------------
sect "7. the host is read from the RUNNING container, not from the fragment"
#
# An undeployed fix must not make this check pass.
# ---------------------------------------------------------------------------
out="$(probe_env nxdomain "$UNHEALTHY_LOG" 'IMMICH_MACHINE_LEARNING_URL=http://some-other-name:3003')"
grep -q 'some-other-name' <<< "$out" \
  || fail "7: the host came from somewhere other than the container's environment: $out"
ok "the container's own environment is the source"

# ---------------------------------------------------------------------------
sect "8. docker absent, or the server not running -> UNKNOWN, never healthy"
# ---------------------------------------------------------------------------
out="$(probe ok "$HEALTHY_LOG" '' true no)"
grep -q '^warning: Immich machine learning is UNKNOWN: docker is not available' <<< "$out" \
  || fail "8: an absent docker was not reported as unknown: $out"
grep -q '^healthy:' <<< "$out" && fail "8: an absent docker still produced a healthy line: $out"
out="$(probe ok "$HEALTHY_LOG" '' false yes)"
grep -q '^warning: Immich machine learning is UNKNOWN: the immich_server container is not running' <<< "$out" \
  || fail "8: a stopped server was not reported as unknown: $out"
grep -q '^healthy:' <<< "$out" && fail "8: a stopped server still produced a healthy line: $out"
ok "both report UNKNOWN and emit no healthy line"

# ---------------------------------------------------------------------------
sect "9. disabled Immich is silent"
# ---------------------------------------------------------------------------
out="$(bash -c "set -uo pipefail; source '$CLI' >/dev/null 2>&1; ENABLE_IMMICH=0; checkup_add() { echo \"\$1: \$2\"; }; checkup_immich_ml" 2>&1)"
[[ -z "${out//[[:space:]]/}" ]] || fail "9: a disabled Immich produced output: $out"
ok "no output when ENABLE_IMMICH=0"

# ---------------------------------------------------------------------------
sect "10. it is registered, or none of the above ever runs"
# ---------------------------------------------------------------------------
grep -qE '^\s*checkup_immich_ml\s*$' "$CLI" \
  || fail "10: checkup_immich_ml is defined but never called from checkup_collect_all"
ok "called from checkup_collect_all"

# ---------------------------------------------------------------------------
sect "11. bin/ was not written"
# ---------------------------------------------------------------------------
cmp -s "$CLI" "$TMP/pristine" || fail "11: the tracked CLI was modified in place"
ok "unchanged"

echo "PASS: $(basename "$0")"
