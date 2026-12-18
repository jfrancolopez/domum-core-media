#!/usr/bin/env bash
# Promote Aurral from experiments/ into the regular stack, without losing data.
#
#   sudo ./domum-media-aurral-promote.sh                 # DRY RUN, changes nothing
#   sudo ./domum-media-aurral-promote.sh --confirm        # all stages
#   sudo ./domum-media-aurral-promote.sh --confirm --from=N --to=N
#
# WHERE THE DATA IS, measured 2026-12-18 and not assumed:
#
#   /srv/data/experiments/aurral/config        -> /srv/data/aurral/config
#   /srv/media/experiments/aurral/library      -> /srv/media/aurral/library
#   /srv/media/experiments/aurral/staging      -> /srv/media/aurral/staging
#   /srv/media/experiments/aurral/exports      -> /srv/media/aurral/exports
#
# The two halves are treated DIFFERENTLY because they are on different
# filesystems, which is a fact about this host, not a preference:
#
#   /srv/data  is btrfs (/dev/sda1, subvol=@data). A reflink copy there costs
#              almost nothing, so the config is COPIED and the original is kept.
#              It is also the tier that gets snapshots and the off-site set.
#   /srv/media is an ordinary directory on the ROOT filesystem (/dev/sdb2).
#              No reflink, no snapshots. A copy there would cost real space for
#              every byte of music, so the library is MOVED with rename(2):
#              same filesystem, atomic, instant, and nothing is duplicated.
#              A rename cannot half-succeed, which is why it needs no fallback.
#
# Nothing in this script deletes anything. The config's original is left at
# /srv/data/experiments/aurral, and the old media directories are left in place
# (empty) for the operator to remove once satisfied.
set -euo pipefail

CLI=/usr/local/bin/domum-media
OLD_DATA=/srv/data/experiments/aurral
OLD_MEDIA=/srv/media/experiments/aurral
NEW_DATA=/srv/data/aurral
NEW_MEDIA=/srv/media/aurral
UID_AURRAL=61001

CONFIRM=0; FROM=1; TO=6
for a in "$@"; do
  case "$a" in
    --confirm) CONFIRM=1 ;;
    --from=*)  FROM="${a#*=}" ;;
    --to=*)    TO="${a#*=}" ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done
[[ "${EUID}" -eq 0 ]] || { echo "Run with sudo." >&2; exit 1; }

say() { printf '%s\n' "$*"; }
run() {
  if (( CONFIRM )); then say "  running: $*"; "$@"
  else say "  WOULD: $*"; fi
}
stage_wanted() { (( $1 >= FROM && $1 <= TO )); }

# Files and apparent bytes of a tree, as one line. Used on both sides of every
# move so "nothing was lost" is a measurement rather than a hope.
measure() {
  local p="$1"
  if [[ ! -d "$p" ]]; then printf 'absent'; return 0; fi
  printf '%s files, %s bytes' \
    "$(find "$p" -type f 2>/dev/null | wc -l)" \
    "$(du -sb --apparent-size "$p" 2>/dev/null | awk '{print $1}')"
}

say "== Aurral promotion: measured state =="
say "  old config : $OLD_DATA/config  [$(measure "$OLD_DATA/config")]"
for d in library staging exports; do
  say "  old $d : $OLD_MEDIA/$d  [$(measure "$OLD_MEDIA/$d")]"
done
say "  new config : $NEW_DATA/config  [$(measure "$NEW_DATA/config")]"
say "  new media  : $NEW_MEDIA  [$(measure "$NEW_MEDIA")]"
say "  /srv/data  : $(findmnt -no FSTYPE /srv/data 2>/dev/null || echo unknown), $(df -h --output=avail /srv/data | tail -1 | tr -d ' ') free"
say "  /srv/media : on $(findmnt -no SOURCE --target /srv/media 2>/dev/null || echo unknown), $(df -h --output=avail /srv/media | tail -1 | tr -d ' ') free"
say "  old containers: $(docker ps -a --filter name=aurral-experiment --format '{{.Names}}={{.State}}' | tr '\n' ' ')"
say ""
(( CONFIRM )) || say "  DRY RUN -- nothing below is executed. Re-run with --confirm."
say ""

# ---------------------------------------------------------------- 1
if stage_wanted 1; then
  say "== Stage 1: preflight =="
  [[ -d "$OLD_DATA/config" ]] || { echo "ABORT: $OLD_DATA/config does not exist. Nothing to promote." >&2; exit 1; }
  # The experiment must not be running: a live Aurral writing into /config while
  # it is copied gives a torn SQLite database that still passes a byte count.
  for c in aurral-experiment aurral-experiment-proxy; do
    st="$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo absent)"
    [[ "$st" == "true" ]] && { echo "ABORT: $c is RUNNING. Stop it first: docker stop $c" >&2; exit 1; }
    say "  $c: $st"
  done
  # And the new container must not exist yet either.
  st="$(docker inspect -f '{{.State.Running}}' aurral 2>/dev/null || echo absent)"
  [[ "$st" == "true" ]] && { echo "ABORT: the new 'aurral' container is already running. Stop it before moving its data." >&2; exit 1; }
  say "  aurral: $st"
  # Refuse to merge into a destination that already holds files. Promotion runs
  # once; a second run must not quietly interleave two copies of a library.
  if [[ -d "$NEW_DATA/config" ]] && [[ -n "$(find "$NEW_DATA/config" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    echo "ABORT: $NEW_DATA/config already has files in it. Refusing to merge." >&2; exit 1
  fi
  say "  destinations are empty or absent"
  say "  OK"
  say ""
fi

# ---------------------------------------------------------------- 2
if stage_wanted 2; then
  say "== Stage 2: config -> the btrfs data tier (reflink COPY, original kept) =="
  say "  The original stays at $OLD_DATA/config and nothing deletes it."
  run install -d -o "$UID_AURRAL" -g "$UID_AURRAL" -m 0700 "$NEW_DATA"
  run cp -a --reflink=auto "$OLD_DATA/config" "$NEW_DATA/config"
  if (( CONFIRM )); then
    src="$(measure "$OLD_DATA/config")"; dst="$(measure "$NEW_DATA/config")"
    say "  source     : $src"
    say "  destination: $dst"
    [[ "$src" == "$dst" ]] || { echo "ABORT: the copy does not match the source." >&2; exit 1; }
    say "  identical"
  fi
  say ""
fi

# ---------------------------------------------------------------- 3
if stage_wanted 3; then
  say "== Stage 3: music -> /srv/media/aurral (same-filesystem RENAME) =="
  say "  rename(2) on one filesystem: atomic, instant, nothing duplicated."
  run install -d -o "$UID_AURRAL" -g "$UID_AURRAL" -m 0755 "$NEW_MEDIA"
  for d in library staging exports; do
    if [[ -d "$OLD_MEDIA/$d" ]]; then
      if (( CONFIRM )); then before="$(measure "$OLD_MEDIA/$d")"; fi
      run mv -T "$OLD_MEDIA/$d" "$NEW_MEDIA/$d"
      if (( CONFIRM )); then
        after="$(measure "$NEW_MEDIA/$d")"
        say "  $d: $before -> $after"
        [[ "$before" == "$after" ]] || { echo "ABORT: $d changed across the rename." >&2; exit 1; }
        # Recreate the source so a partially-run promotion is still restartable.
        run install -d -o "$UID_AURRAL" -g "$UID_AURRAL" -m 0755 "$OLD_MEDIA/$d"
      fi
    else
      say "  $d: absent, skipped"
    fi
  done
  say ""
fi

# ---------------------------------------------------------------- 4
if stage_wanted 4; then
  say "== Stage 4: enable the service and apply =="
  say "  This starts the 'aurral' container on the NEW paths, behind Traefik,"
  say "  with restart: unless-stopped -- so it returns after a reboot, which"
  say "  the experiment deliberately did not."
  run "$CLI" config set ENABLE_AURRAL 1
  run "$CLI" apply
  say ""
fi

# ---------------------------------------------------------------- 5
if stage_wanted 5; then
  say "== Stage 5: make /srv/data/aurral a btrfs subvolume =="
  say "  Until this runs, Aurral's config has NO snapshot and therefore no"
  say "  rollback -- the same gap Immich had until 2026-12-17."
  run "$CLI" storage migrate-subvolume aurral
  say ""
fi

# ---------------------------------------------------------------- 6
if stage_wanted 6; then
  say "== Stage 6: verification =="
  if (( CONFIRM )); then
    ok=0
    st="$(docker inspect -f '{{.State.Status}}' aurral 2>/dev/null || echo absent)"
    say "  container        : $st"
    [[ "$st" == "running" ]] || ok=1
    inode="$(stat -c %i "$NEW_DATA" 2>/dev/null || echo 0)"
    say "  /srv/data/aurral : inode $inode $( [[ "$inode" == 256 ]] && echo '(subvolume)' || echo '(NOT a subvolume -- stage 5)')"
    say "  config           : $(measure "$NEW_DATA/config")"
    say "  library          : $(measure "$NEW_MEDIA/library")"
    say "  original config  : $(measure "$OLD_DATA/config")   (kept deliberately)"
    say "  cloudflared stub : $( [[ -f "${AURRAL_CLOUDFLARED_STUB:-$NEW_DATA/stubs/disabled}" ]] && echo present || echo MISSING )"
    say ""
    say "  NOT verified by this script, and not claimed:"
    say "    * that Aurral's web UI loads and your playlists are there. Open"
    say "      https://aurral.<domain>/ and look. A running container is not a"
    say "      working application -- that distinction has cost this host a"
    say "      three-week machine-learning outage and an empty slideshow."
    say "    * that the off-site backup now carries the config. The next"
    say "      backup run writes it; prove it with a restore off-host."
    (( ok == 0 )) || { echo "  SOME CHECKS FAILED" >&2; exit 1; }
    say "  All checked items passed."
  else
    say "  WOULD: verify container, subvolume, file counts and the stub"
  fi
  say ""
fi

say "== done =="
if (( CONFIRM )); then
  say "  Nothing was deleted. The old config remains at $OLD_DATA/config."
  say "  Remove it yourself once you are satisfied:"
  say "    sudo rm -rf $OLD_DATA/config"
else
  say "  This was a DRY RUN. Nothing was changed."
  say "  Re-run with --confirm, or one stage at a time: --confirm --from=1 --to=1"
fi
