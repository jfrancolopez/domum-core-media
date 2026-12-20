#!/usr/bin/env bash
# Every service that keeps durable state must be known to EVERY registry that
# protects it. Registering a service in some of them and not the rest is how a
# service ends up looking managed while being unprotected.
#
# Measured 2026-12-20. Aurral was registered in service_lifecycle_specs,
# service_data_path, service_backup_required, migrate_allowed_service,
# compose_files_for_enabled_services, managed_image_specs, managed_route_hosts
# and ensure_dirs -- eight places -- and missed in snapshot_subvolumes and
# service_state_models. /srv/data/aurral had just been converted to a Btrfs
# subvolume FOR THE PURPOSE of being snapshotted, and `snapshot create`
# reported "6 created, 0 skipped, 0 failed" while protecting none of it. The
# count was true and the conclusion an operator would draw from it was false.
#
# So this does not check Aurral. It derives the expected set from the service
# registry and checks them all, which is the only version that protects the
# service added after this one.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$ROOT/bin/domum-media"
fails=0; n=0
ok()  { n=$((n+1)); printf '  ok    %s\n' "$*"; }
bad() { n=$((n+1)); fails=$((fails+1)); printf '  FAIL  %s\n' "$*"; }
sect(){ printf '== %s ==\n' "$*"; }

# The canonical list of managed services, from the registry the CLI itself
# drives its lifecycle from.
specs="$(awk '/^service_lifecycle_specs\(\) \{/,/^EOF$/' "$CLI" | grep '|' || true)"
services="$(cut -d'|' -f1 <<< "$specs" | grep -v '^$' | sort -u)"
svc_n="$(grep -c . <<< "$services" || true)"
(( svc_n >= 5 )) || { echo "FAIL: only $svc_n service(s) parsed from service_lifecycle_specs; the pattern is stale" >&2; exit 1; }

sect "0. the registry parsed"
echo "   $svc_n services: $(tr '\n' ' ' <<< "$services")"

# Services whose durable state lives on the protected data tier, i.e. the ones
# a Btrfs snapshot is the recovery mechanism for. Derived from the CLI's own
# service_data_path rather than listed here.
dp="$(awk '/^service_data_path\(\) \{/,/^\}/' "$CLI")"

sect "1. every service with a data path is in snapshot_subvolumes"
# snapshot_subvolumes is the list `snapshot create` iterates. A service absent
# from it is never snapshotted, whatever its directory is.
snap="$(awk '/^snapshot_subvolumes\(\) \{/,/^\}/' "$CLI" | grep -oE 'for svc in [a-z0-9 _-]+' | sed 's/for svc in //')"
[[ -n "$snap" ]] || { echo "FAIL: could not read snapshot_subvolumes' service list" >&2; exit 1; }
echo "   snapshot_subvolumes covers: $snap"
missing=""
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  # Only services service_data_path actually answers for.
  grep -qE "^[[:space:]]*(.*\|)?$svc\)" <<< "$dp" || continue
  [[ " $snap " == *" $svc "* ]] || missing+=" $svc"
done <<< "$services"
[[ -z "$missing" ]] \
  && ok "every service with a data path is snapshotted" \
  || bad "these have durable state but are NEVER snapshotted:$missing"

sect "2. every managed service has a declared state model"
# A service with no model makes the upgrade-protection gate report
# "unknown no state model is declared", which is a gate that cannot decide.
models="$(awk '/^service_state_models\(\) \{/,/^EOF$/' "$CLI" | grep '|' | cut -d'|' -f1 | sort -u)"
mod_n="$(grep -c . <<< "$models" || true)"
(( mod_n >= 5 )) || bad "only $mod_n state model(s) parsed; the pattern is stale"
echo "   models declared for: $(tr '\n' ' ' <<< "$models")"
undeclared=""
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  grep -qxF "$svc" <<< "$models" || undeclared+=" $svc"
done <<< "$services"
[[ -z "$undeclared" ]] \
  && ok "every managed service declares a state model" \
  || bad "no state model declared for:$undeclared"

sect "3. every service needing a backup also gets a snapshot"
# Off-site and local protection are different mechanisms, but a service
# important enough for one and absent from the other is almost always an
# oversight rather than a decision.
bk="$(awk '/^service_backup_required\(\) \{/,/^\}/' "$CLI")"
gap=""
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  grep -qE "(^|\|)$svc(\||\))" <<< "$bk" || continue
  [[ " $snap " == *" $svc "* ]] || gap+=" $svc"
done <<< "$services"
[[ -z "$gap" ]] \
  && ok "every backup-required service is also snapshotted" \
  || bad "backup-required but never snapshotted:$gap"

sect "4. NEGATIVE CONTROL: section 1 must fail when a service is dropped"
# Without this, a clean verdict is indistinguishable from a check that compares
# nothing against nothing.
probe_snap="${snap/ aurral/}"
if [[ "$probe_snap" == "$snap" ]]; then
  bad "could not construct the control: 'aurral' is not in the snapshot list"
else
  probe_missing=""
  while IFS= read -r svc; do
    [[ -n "$svc" ]] || continue
    grep -qE "^[[:space:]]*(.*\|)?$svc\)" <<< "$dp" || continue
    [[ " $probe_snap " == *" $svc "* ]] || probe_missing+=" $svc"
  done <<< "$services"
  [[ "$probe_missing" == " aurral" ]] \
    && ok "removing aurral from the list is detected, so section 1 can fail" \
    || bad "the control did not isolate the removal; it found:'$probe_missing'"
fi

printf '\n%s\n' "$( ((fails==0)) && echo "OK: $n checks passed across $svc_n services" || echo "FAILED: $fails of $n" )"
exit $(( fails > 0 ? 1 : 0 ))
