#!/usr/bin/env bash
# Deploy the accumulated recovery-REPORTING fixes, and nothing else.
#
# WHAT THIS CHANGES
#
#   /usr/local/bin/domum-media           (if its hash differs)
#   /usr/local/bin/domum-media-backup    (if its hash differs)
#   /opt/domum-core-media                fast-forwarded to origin/main
#   operator/ scripts inside that checkout, as part of the fast-forward
#   /etc/systemd/system/domum-media-weekly-report.{service,timer}
#       Installed if their hashes differ, then `systemctl daemon-reload`.
#       NEITHER IS ENABLED OR STARTED by this script. The weekly unit carries
#       the report and `health-notify` steps, so installing the file is what
#       makes them available; enabling the timer stays an explicit operator
#       decision.
#
#       BUT INSTALLING IT IS NOT NECESSARILY INERT. If the timer is ALREADY
#       enabled -- which it is on this host, and has been since 2026-10-20 --
#       the new ExecStart lines run at the next firing. So the closing report
#       reads `systemctl is-enabled` and says which of the two situations the
#       operator is in, rather than asserting the one that happened to be true
#       when this script was written.
#
# WHAT IT DOES NOT TOUCH: containers, images, systemd units other than the
# two above, timers, Restic schedules, Restic exclusions, the Immich database,
# originals, Btrfs subvolumes, snapshots, recovery archives, and the production
# configuration (untracked, so a fast-forward cannot disturb it).
#
# No service is stopped, started or recreated. BUT THE FAST-FORWARD CHANGES
# EVERY TRACKED FILE IN THE CHECKOUT, compose files included, and one directory
# of them is LIVE: compose/proxy/traefik is bind-mounted into the running
# traefik, so traefik.yml takes effect on that container's next start and
# dynamic/ immediately. This header used to say "compose files" were untouched,
# which is how #199's container-dependent traefik.yml change reached a running
# container unnoticed (2026-11-18 to 11-20). See CLAUDE.md.
#
# WHY NO BAKED-IN REVISION. A revision constant inside the repository it pins
# goes stale by construction, and a deployment script asserting an absolute
# production state has aborted a correct deployment here before -- at its own
# stage 7, after every mutation had already succeeded. So:
#
#   * the revision to deploy is whatever `origin/main` is at run time;
#   * `--expect-revision <sha>` pins it, supplied by the OPERATOR, not stored;
#   * the only invariant asserted afterwards is the one that cannot go stale:
#     each installed file's sha256 equals that file in the production checkout.
#
# It also asserts nothing about which service is in which protection state.
# That is live state this deployment neither controls nor changes.
set -euo pipefail

# Roots are overridable ONLY so this script can be rehearsed. They default to
# the production paths, and a rehearsal must run the checks as written.
CHECKOUT="${DOMUM_DEPLOY_CHECKOUT:-/opt/domum-core-media}"
BIN_DIR="${DOMUM_DEPLOY_BIN_DIR:-/usr/local/bin}"
LIB_DIR="${DOMUM_DEPLOY_LIB_DIR:-/usr/local/lib/domum-media}"
UNIT_DIR="${DOMUM_DEPLOY_UNIT_DIR:-/etc/systemd/system}"
REMOTE="${DOMUM_DEPLOY_REMOTE:-origin}"
BRANCH="${DOMUM_DEPLOY_BRANCH:-main}"

# Where this script lives inside the repository, so it can tell when a
# fast-forward replaces IT.
SELF_REL="operator/domum-media-deploy-reporting-fixes.sh"
REEXECED="${DOMUM_DEPLOY_REEXECED:-0}"

CONFIRM=0
EXPECT_REV=""
SKIP_BEHAVIOUR=0
ACCEPT_MOUNTED=0
for a in "$@"; do
  case "$a" in
    --confirm)          CONFIRM=1 ;;
    --expect-revision=*) EXPECT_REV="${a#*=}" ;;
    --no-behaviour-check) SKIP_BEHAVIOUR=1 ;;
    --accept-mounted-changes) ACCEPT_MOUNTED=1 ;;
    -h|--help)
      printf 'Usage: %s [--confirm] [--expect-revision=<sha>] [--no-behaviour-check] [--accept-mounted-changes]\n' "${0##*/}"
      printf '  Without --confirm, reports what WOULD change and exits 0.\n'
      printf '  --accept-mounted-changes: the fast-forward changes a file a RUNNING\n'
      printf '  container bind-mounts, and the operator has checked it is safe.\n'
      exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$a" >&2; exit 64 ;;
  esac
done

abort() { printf 'ABORT: %s\n' "$*" >&2; exit 1; }
say()   { printf '  %s\n' "$*"; }

# The roots above say they are overridable "ONLY so this script can be
# rehearsed" -- and then this gate made an unprivileged rehearsal impossible,
# so that path had never once been exercised. A rehearsal nobody can run is
# not a safety net.
#
# DOMUM_DEPLOY_REHEARSAL=1 relaxes the root gate and NOTHING else. It cannot
# reach production, because it requires every one of the four roots to have
# been moved OFF its production default: the defaults are the production paths,
# so a real deployment can never satisfy this and never skips the gate. If any
# root is still production, the gate stands -- and says why, rather than
# silently ignoring the variable.
if [ "${DOMUM_DEPLOY_REHEARSAL:-0}" = "1" ]; then
  for _pair in \
    "CHECKOUT=/opt/domum-core-media" \
    "BIN_DIR=/usr/local/bin" \
    "LIB_DIR=/usr/local/lib/domum-media" \
    "UNIT_DIR=/etc/systemd/system"; do
    _name="${_pair%%=*}"; _default="${_pair#*=}"
    # Indirect expansion, not eval: shellcheck cannot see through eval and
    # flagged the result SC2154, and operator/*.sh is checked at
    # severity=warning in CI.
    _value="${!_name}"
    [ "$_value" != "$_default" ] || abort \
      "DOMUM_DEPLOY_REHEARSAL=1 but $_name is still the production path $_default. A rehearsal must point every root somewhere disposable; set DOMUM_DEPLOY_${_name} first."
  done
  say "REHEARSAL: root gate relaxed; all four roots point away from production"
else
  [ "$(id -u)" -eq 0 ] || abort "must run as root: it installs into $BIN_DIR"
fi
[ -d "$CHECKOUT/.git" ] || abort "not a git checkout: $CHECKOUT"
command -v jq >/dev/null 2>&1 || abort "jq is required to verify the new output"

SELF_HASH="$(sha256sum "$0" | cut -d' ' -f1)"

printf '== domum-media reporting deployment ==\n'
say "checkout : $CHECKOUT"
say "binaries : $BIN_DIR"

# ---------------------------------------------------------------------------
# 1. The checkout must hold nothing of its own that a fast-forward would lose.
# ---------------------------------------------------------------------------
DIRTY="$(git -C "$CHECKOUT" status --porcelain --untracked-files=normal)"
if [ -n "$DIRTY" ]; then
  # The production configuration is deliberately untracked and must survive, so
  # an ignored file is fine; anything else is drift this script will not judge.
  printf 'ABORT: the production checkout has local changes:\n%s\n' "$DIRTY" >&2
  abort "resolve them deliberately; this script will not discard work"
fi
say "checkout is clean (tracked and untracked)"

# ---------------------------------------------------------------------------
# 2. Fast-forward only. Never reset --hard: a fast-forward cannot discard a
#    commit, and git refuses it outright when history has diverged.
# ---------------------------------------------------------------------------
BEFORE_REV="$(git -C "$CHECKOUT" rev-parse HEAD)"
git -C "$CHECKOUT" fetch --quiet "$REMOTE" "$BRANCH" || abort "fetch failed"
TARGET_REV="$(git -C "$CHECKOUT" rev-parse "$REMOTE/$BRANCH")"

if [ -n "$EXPECT_REV" ]; then
  case "$TARGET_REV" in
    "$EXPECT_REV"*) : ;;
    *) abort "$REMOTE/$BRANCH is ${TARGET_REV:0:12}, not the expected $EXPECT_REV" ;;
  esac
  say "revision matches --expect-revision"
fi

if [ "$BEFORE_REV" = "$TARGET_REV" ]; then
  say "checkout already at ${TARGET_REV:0:12}"
else
  git -C "$CHECKOUT" merge-base --is-ancestor "$BEFORE_REV" "$TARGET_REV" \
    || abort "the checkout is NOT an ancestor of $REMOTE/$BRANCH -- a
fast-forward would be a rewrite. Investigate before deploying."
  # A dry run must not describe an action in the indicative. This said
  # "fast-forward: X -> Y" before the --confirm gate, which reads as though the
  # checkout had already moved -- it had not, and the operator had to be told
  # so afterwards. A report that implies a mutation it did not make is the
  # defect this project keeps correcting, and a deployment script is the worst
  # place for it.
  if [ "$CONFIRM" -eq 1 ]; then
    say "fast-forward: ${BEFORE_REV:0:12} -> ${TARGET_REV:0:12}"
  else
    say "WOULD fast-forward: ${BEFORE_REV:0:12} -> ${TARGET_REV:0:12} (not done yet)"
  fi
fi

# ---------------------------------------------------------------------------
# 2b. Files the fast-forward would change UNDER A RUNNING CONTAINER'S MOUNT.
#
# The fast-forward is a deployment of every tracked file, and a file a running
# container bind-mounts from the checkout takes effect on that container's next
# START -- a reboot, a Docker upgrade, a `docker restart` -- not when anyone
# reviews it. Production, 2026-11-18 -> 11-23: the fast-forward rewrote
# compose/proxy/traefik/traefik.yml for a container definition that did not
# exist yet; a Docker upgrade restarted traefik five days later and every
# HTTPS route returned 404. Whether such a change is compatible cannot be
# decided here, so it is NAMED, and --confirm refuses unless the operator says
# they checked it. Mounts are read from the running containers, never from a
# list, so a new mount is covered without an edit.
# ---------------------------------------------------------------------------
MOUNTED_CHANGES=""
if [ "$BEFORE_REV" != "$TARGET_REV" ]; then
  command -v docker >/dev/null 2>&1 \
    || abort "docker is required to find files mounted into running containers"
  RUNNING_IDS="$(docker ps -q)" \
    || abort "could not list running containers; cannot tell what the fast-forward reaches"
  MOUNT_LINES=""
  if [ -n "$RUNNING_IDS" ]; then
    # shellcheck disable=SC2086  # one id per word, by construction
    MOUNT_LINES="$(docker inspect -f '{{$n := .Name}}{{range .Mounts}}{{if eq .Type "bind"}}{{$n}}{{"\t"}}{{.Source}}{{"\n"}}{{end}}{{end}}' $RUNNING_IDS)" \
      || abort "could not read container mounts; cannot tell what the fast-forward reaches"
  fi
  while IFS="$(printf '\t')" read -r cname src; do
    [ -n "$src" ] || continue
    case "$src" in
      "$CHECKOUT")   rel="." ;;
      "$CHECKOUT"/*) rel="${src#"$CHECKOUT"/}" ;;
      *) continue ;;
    esac
    changed="$(git -C "$CHECKOUT" diff --name-only "$BEFORE_REV" "$TARGET_REV" -- "$rel")" \
      || abort "git diff failed for $rel"
    [ -n "$changed" ] || continue
    while IFS= read -r f; do
      MOUNTED_CHANGES="${MOUNTED_CHANGES}${cname#/}: ${f}
"
    done <<< "$changed"
  done <<< "$MOUNT_LINES"
fi
if [ -n "$MOUNTED_CHANGES" ]; then
  printf '\n  %s\n' "LIVE-MOUNTED: this fast-forward changes files a RUNNING container"
  printf '  %s\n' "bind-mounts. They take effect on that container's next start (reboot,"
  printf '  %s\n' "Docker upgrade, restart) and must work with the definition RUNNING now:"
  printf '%s' "$MOUNTED_CHANGES" | sed 's/^/      /'
  if [ "$ACCEPT_MOUNTED" -eq 1 ]; then
    say "accepted by the operator (--accept-mounted-changes)"
  else
    say "--confirm REFUSES these unless --accept-mounted-changes is given."
  fi
fi

# ---------------------------------------------------------------------------
# 3. State the hashes BEFORE changing anything.
# ---------------------------------------------------------------------------
# installed path : path within the repository
TARGETS="
$BIN_DIR/domum-media:bin/domum-media
$BIN_DIR/domum-media-backup:bin/domum-media-backup
$LIB_DIR/domum-media-report:bin/domum-media-report
"

# Unit files, installed 0644 into the systemd directory. Deliberately a
# separate list: a different mode, a different destination, and a daemon-reload
# afterwards. Installing a unit neither enables nor starts it.
UNIT_TARGETS="
$UNIT_DIR/domum-media-weekly-report.service:systemd/domum-media-weekly-report.service
$UNIT_DIR/domum-media-weekly-report.timer:systemd/domum-media-weekly-report.timer
"

hash_of() { [ -f "$1" ] && sha256sum "$1" | cut -d' ' -f1 || printf 'ABSENT'; }
blob_of() { git -C "$CHECKOUT" show "$TARGET_REV:$1" | sha256sum | cut -d' ' -f1; }

printf '\n  %-42s %-14s %-14s %s\n' FILE INSTALLED TARGET ACTION
CHANGES=0
for entry in $TARGETS $UNIT_TARGETS; do
  inst="${entry%%:*}"; rel="${entry##*:}"
  have="$(hash_of "$inst")"; want="$(blob_of "$rel")"
  if [ "$have" = "$want" ]; then act="unchanged"; else act="INSTALL"; CHANGES=$((CHANGES+1)); fi
  printf '  %-42s %-14s %-14s %s\n' "$rel" "${have:0:12}" "${want:0:12}" "$act"
done

if [ "$CONFIRM" -ne 1 ]; then
  if [ -f "$CHECKOUT/$SELF_REL" ] \
     && [ "$SELF_HASH" != "$(git -C "$CHECKOUT" show "$TARGET_REV:$SELF_REL" | sha256sum | cut -d' ' -f1)" ]; then
    printf '\n  %s\n' "NOTE: this deployment script itself changes in that revision."
    printf '  %s\n' "A --confirm run will fast-forward, then hand over to the new"
    printf '  %s\n' "version, so the list above may grow. That is deliberate."
  fi
  printf '\n  %s\n' "DRY RUN. $CHANGES file(s) would be installed; nothing was changed."
  printf '  %s\n' "Re-run with --confirm to apply."
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. Apply: fast-forward the checkout, then install only what differs.
# ---------------------------------------------------------------------------
printf '\n'
if [ -n "$MOUNTED_CHANGES" ] && [ "$ACCEPT_MOUNTED" -ne 1 ]; then
  abort "the fast-forward changes files mounted into running containers (listed
above). Nothing was changed. Check each works with the RUNNING container
definition, then re-run with --accept-mounted-changes."
fi
if [ "$BEFORE_REV" != "$TARGET_REV" ]; then
  git -C "$CHECKOUT" merge --ff-only "$REMOTE/$BRANCH" >/dev/null \
    || abort "fast-forward failed"
  say "checkout now at $(git -C "$CHECKOUT" rev-parse --short HEAD)"
fi

# A script cannot deploy its own replacement.
#
# This happened, in production, 2026-10-20: the fast-forward installed a NEWER
# version of this very file into the checkout, while the shell went on executing
# the version it had already started. That older logic knew nothing about the
# systemd units added in the same revision, so it installed one binary, skipped
# both unit files, and printed "== deployed ==" as though the job were complete.
# `systemctl cat` then reported "No files found" and the operator had to be told
# why.
#
# So once the checkout holds a different copy of this script than the one
# running, hand over to it. The guard makes it exactly once: the replacement
# sees DOMUM_DEPLOY_REEXECED=1, and by then the fast-forward is a no-op, so the
# second pass does all the installing with the complete target list.
if [ "$REEXECED" -eq 0 ] && [ -f "$CHECKOUT/$SELF_REL" ]; then
  if [ "$SELF_HASH" != "$(sha256sum "$CHECKOUT/$SELF_REL" | cut -d' ' -f1)" ]; then
    say "this deployment script changed in that fast-forward; handing over to the new one"
    exec env DOMUM_DEPLOY_REEXECED=1 bash "$CHECKOUT/$SELF_REL" "$@"
  fi
fi

for entry in $TARGETS; do
  inst="${entry%%:*}"; rel="${entry##*:}"
  src="$CHECKOUT/$rel"
  [ -f "$src" ] || abort "missing in the checkout after fast-forward: $rel"
  if [ "$(hash_of "$inst")" != "$(sha256sum "$src" | cut -d' ' -f1)" ]; then
    install -D -m 0755 "$src" "$inst" || abort "install failed: $inst"
    say "installed $inst"
  fi
done

UNITS_CHANGED=0
for entry in $UNIT_TARGETS; do
  inst="${entry%%:*}"; rel="${entry##*:}"
  src="$CHECKOUT/$rel"
  [ -f "$src" ] || abort "missing in the checkout after fast-forward: $rel"
  if [ "$(hash_of "$inst")" != "$(sha256sum "$src" | cut -d' ' -f1)" ]; then
    install -D -m 0644 "$src" "$inst" || abort "install failed: $inst"
    say "installed $inst (not enabled, not started)"
    UNITS_CHANGED=1
  fi
done
if [ "$UNITS_CHANGED" -eq 1 ]; then
  systemctl daemon-reload || abort "systemctl daemon-reload failed"
  say "systemd reloaded; no unit was enabled or started"
fi

# ---------------------------------------------------------------------------
# 5. The invariant that cannot go stale: installed == checkout, for every file.
# ---------------------------------------------------------------------------
printf '\n'
for entry in $TARGETS $UNIT_TARGETS; do
  inst="${entry%%:*}"; rel="${entry##*:}"
  a="$(hash_of "$inst")"; b="$(sha256sum "$CHECKOUT/$rel" | cut -d' ' -f1)"
  [ "$a" = "$b" ] || abort "$inst does not match $CHECKOUT/$rel after install"
  say "verified ${rel##*/} ${a:0:12}"
done

# ---------------------------------------------------------------------------
# 6. Behaviour, asserted through the machine-readable contract -- never prose.
#
# The point of this deployment is that a missing original is CLASSIFIED rather
# than reported as a bare absence. So the proof is that the JSON carries the
# classification keys and a verdict from the known set. Counts are printed for
# the operator and deliberately NOT asserted: the library changes hourly.
# ---------------------------------------------------------------------------
if [ "$SKIP_BEHAVIOUR" -ne 1 ]; then
  printf '\n'
  # `--json` prints the machine-readable line and THEN the human report, so the
  # JSON is the FIRST line starting with '{' -- not the last line, which is
  # prose. Extracted from a captured variable with no pipe: `| tail`/`| head`
  # short-circuits and can report 141 under pipefail.
  COV_OUT="$("$BIN_DIR/domum-media-backup" verify-snapshot-coverage cloud --json 2>/dev/null || true)"
  COV_JSON="$(sed -n '/^{/{p;q;}' <<< "$COV_OUT")"
  if [ -z "$COV_JSON" ]; then
    # Name BOTH causes, and say what already happened. The install and the
    # installed == checkout invariant are both above this point, so an abort
    # here must not read as "nothing was deployed". `verify-snapshot-coverage`
    # DIES without printing JSON when the Immich asset table cannot be read --
    # which is a finding about the library, not about the binary.
    abort "no --json output from verify-snapshot-coverage. The files above ARE
installed and verified; this is a check that could not run. It dies without
printing JSON when the Immich asset table cannot be read, so look there before
suspecting the build."
  fi

  # An UNKNOWN verdict WITH A REASON is the build answering, not failing.
  #
  # Those replies carry only target/snapshot/result/reason by design -- there is
  # nothing to classify when the snapshot could not be listed at all -- so
  # demanding the classification keys here would abort a COMPLETED deployment
  # and blame the binary for a repository that was locked or unreachable. "I
  # could not check it" is not "it is broken", and a check that names the wrong
  # cause at the moment of deployment is the defect this project keeps
  # correcting.
  COV_RESULT="$(jq -r '.result // empty' <<< "$COV_JSON" 2>/dev/null || true)"
  COV_REASON="$(jq -r '.reason // empty' <<< "$COV_JSON" 2>/dev/null || true)"
  if [ "$COV_RESULT" = "unknown" ] && [ -n "$COV_REASON" ]; then
    say "coverage  : UNKNOWN -- $COV_REASON"
    printf '\n  %s\n' "NOTE: the coverage check reached no verdict ($COV_REASON)."
    printf '  %s\n' "The files above ARE installed and verified. This is a finding about"
    printf '  %s\n' "the repository or the library, not a deployment problem. Investigate"
    printf '  %s\n' "it separately."
  else
    jq -e 'has("missing_classified") and has("missing_backup_gap")
           and has("missing_pending_next_backup") and has("missing_timing_unknown")' \
       >/dev/null <<< "$COV_JSON" \
      || abort "the installed build does not emit the classification keys"
    jq -e '.result as $r
           | ["covered","pending","gap","unknown"] | index($r) != null' \
       >/dev/null <<< "$COV_JSON" \
      || abort "the installed build reported a verdict outside the known set"
    say "classification keys present; verdict: $(jq -r '.result' <<< "$COV_JSON")"
    say "backed up : $(jq -r '.in_snapshot' <<< "$COV_JSON") of $(jq -r '.originals' <<< "$COV_JSON")"
    say "gap       : $(jq -r '.missing_backup_gap' <<< "$COV_JSON")"
    say "pending   : $(jq -r '.missing_pending_next_backup' <<< "$COV_JSON")"
    say "unknown   : $(jq -r '.missing_timing_unknown' <<< "$COV_JSON")"
    if [ "$(jq -r '.missing_backup_gap' <<< "$COV_JSON")" != "0" ]; then
      printf '\n  %s\n' "NOTE: a BACKUP GAP is reported. That is a real finding, not a"
      printf '  %s\n' "deployment problem. Investigate it separately."
    fi
  fi
fi

printf '\n== deployed ==\n'
say "revision  : $(git -C "$CHECKOUT" rev-parse --short HEAD)"
if [ "${UNITS_CHANGED:-0}" -eq 1 ]; then
  # Whether installing the unit is INERT depends on live state this script does
  # not control: if the timer was already enabled before this run, the new
  # ExecStart lines take effect at the next firing and the first of them MAILS
  # the weekly report. The message therefore READS the timer's state instead of
  # asserting it. Saying "installed but NOT enabled" on a host whose timer has
  # been enabled for weeks is a report describing a state the host is not in,
  # which is the defect this project keeps correcting -- and the operator reads
  # this line at the one moment it decides whether to expect mail.
  #
  # `is-enabled` is a QUERY: it enables nothing. An unreadable or absent answer
  # is reported as unknown rather than as either state.
  TIMER_UNIT="domum-media-weekly-report.timer"
  TIMER_STATE="$(systemctl is-enabled "$TIMER_UNIT" 2>/dev/null || true)"
  case "$TIMER_STATE" in
    enabled|enabled-runtime|static|alias|indirect|generated)
      NEXT_FIRE="$(systemctl show -p NextElapseUSecRealtime --value "$TIMER_UNIT" 2>/dev/null || true)"
      printf '\n  %s\n' "The weekly report + health notification unit is INSTALLED, and its"
      printf '  %s\n' "timer was ALREADY $TIMER_STATE before this run. This deployment"
      printf '  %s\n' "enabled nothing, started nothing and sent nothing -- but the new"
      printf '  %s\n' "ExecStart lines take effect at the next firing, and the FIRST of"
      printf '  %s\n' "them mails the weekly report whether or not anything is wrong."
      [ -n "$NEXT_FIRE" ] && printf '\n    %s\n' "next firing: $NEXT_FIRE"
      printf '\n  %s\n' "To see exactly what it will send, without sending anything:"
      printf '\n    %s\n' "sudo domum-media report weekly --stdout"
      printf '    %s\n' "sudo domum-media health-notify --dry-run"
      ;;
    *)
      printf '\n  %s\n' "The weekly report + health notification unit is INSTALLED but NOT"
      printf '  %s\n' "enabled${TIMER_STATE:+ (systemd reports: $TIMER_STATE)}. Once enabled it"
      printf '  %s\n' "mails the weekly report EVERY Sunday, healthy or not, plus an alert"
      printf '  %s\n' "only when something needs attention. To see both without sending:"
      printf '\n    %s\n' "sudo domum-media health-notify --dry-run"
      printf '    %s\n' "sudo systemctl enable --now domum-media-weekly-report.timer"
      ;;
  esac
fi
say "checkout  : every tracked file fast-forwarded -- compose/proxy/traefik is LIVE in"
say "            the running traefik (static config on its next start, dynamic/ now)"
say "untouched : containers, images, OTHER systemd units, timers, Restic"
say "            schedules and exclusions, the Immich database, originals,"
say "            Btrfs subvolumes, snapshots, recovery archives, and the"
say "            production configuration"
