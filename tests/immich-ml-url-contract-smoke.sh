#!/usr/bin/env bash
set -uo pipefail

# The machine-learning URL, asserted against the RENDERED compose configuration
# and against the IMAGE's own default -- never against prose.
#
# The defect this pins was live in production from 2026-11-25 to 2026-12-16 and
# nothing reported it. Immich defaults its model-server URL to upstream's
# service name, which uses HYPHENS:
#
#   urls: [process.env.IMMICH_MACHINE_LEARNING_URL
#          || 'http://immich-machine-learning:3003']
#
# This deployment names containers with UNDERSCORES, so that default resolved
# to nothing, every inference request failed at DNS, and 26,388 assets produced
# zero embeddings and zero faces while every container reported healthy.
#
# So the coupling asserted here is the one that actually breaks: the host in
# IMMICH_MACHINE_LEARNING_URL must equal the machine-learning service's
# container_name. Renaming EITHER side fails this test.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FRAGMENT="$REPO_ROOT/compose/photos/immich.yml"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

command -v docker >/dev/null 2>&1 || fail "docker is unavailable"
docker compose version >/dev/null 2>&1 || fail "the Docker Compose plugin is unavailable"
command -v jq >/dev/null 2>&1 || fail "jq is unavailable"
[[ -f "$FRAGMENT" ]] || fail "missing $FRAGMENT"

cd "$REPO_ROOT"
args=(-f compose/base.yml)
while IFS= read -r f; do args+=(-f "$f"); done \
  < <(find compose -name '*.yml' -not -path 'compose/base.yml' -not -path '*/traefik/*' | sort)
# -f paths are resolved against the CURRENT DIRECTORY, not against
# --project-directory. The first version of this test rendered the mutated tree
# from the real repository's directory, so compose read the ORIGINAL fragments
# and section 7 reported the mutation had no effect. Render from inside the
# tree being rendered, in a subshell so the caller's directory is untouched.
render() {
  ( cd "$1" || exit 1
    env -i PATH="$PATH" HOME="${HOME:-/nonexistent}" \
      docker compose --project-directory "$1" --env-file config/ci.env \
      "${args[@]}" config --format json 2>/dev/null )
}
rendered="$(render "$REPO_ROOT")" || fail "the compose fragments do not render"
printf '%s' "$rendered" > "$TMP/rendered.json"
q() { jq -r "$1" "$TMP/rendered.json"; }

# ---------------------------------------------------------------------------
sect "1. the server is given an explicit machine-learning URL"
# ---------------------------------------------------------------------------
url="$(q '.services.immich_server.environment.IMMICH_MACHINE_LEARNING_URL // empty')"
[[ -n "$url" ]] \
  || fail "1: immich_server has no IMMICH_MACHINE_LEARNING_URL. Immich then falls back to
http://immich-machine-learning:3003, which does not resolve here, and machine
learning fails at DNS on every job while reporting healthy."
ok "$url"

# ---------------------------------------------------------------------------
sect "2. its host equals the machine-learning service's container_name"
# ---------------------------------------------------------------------------
cname="$(q '.services.immich_machine_learning.container_name // empty')"
[[ -n "$cname" ]] || fail "2: immich_machine_learning has no container_name"
hostport="${url#http://}"; hostport="${hostport%%/*}"
host="${hostport%%:*}"; port="${hostport##*:}"
[[ "$host" == "$cname" ]] \
  || fail "2: the URL points at '$host' but the container is named '$cname'.
Docker resolves the container name on domum-internal; these must be equal."
ok "host $host == container_name $cname"

# ---------------------------------------------------------------------------
sect "3. the port is the one the model server listens on"
# ---------------------------------------------------------------------------
[[ "$port" == "3003" ]] || fail "3: port is $port, not 3003"
ok "port 3003"

# ---------------------------------------------------------------------------
sect "4. both containers share a network, or the name cannot resolve"
# ---------------------------------------------------------------------------
mapfile -t snets < <(q '.services.immich_server.networks | keys[]')
mapfile -t mnets < <(q '.services.immich_machine_learning.networks | keys[]')
shared=""
for a in "${snets[@]}"; do
  for b in "${mnets[@]}"; do [[ "$a" == "$b" ]] && shared="$a"; done
done
[[ -n "$shared" ]] \
  || fail "4: immich_server is on [${snets[*]}] and immich_machine_learning is on
[${mnets[*]}] -- no shared network, so $host cannot resolve from the server."
ok "both on $shared"

# ---------------------------------------------------------------------------
sect "5. the model server publishes no host port"
# ---------------------------------------------------------------------------
nports="$(q '.services.immich_machine_learning.ports | length')"
[[ "$nports" == "0" || "$nports" == "null" ]] \
  || fail "5: immich_machine_learning publishes $nports host port(s); it is reached
over the internal network and needs none."
ok "no published ports"

# ---------------------------------------------------------------------------
sect "6. the upstream default really is the hyphenated name (not assumed)"
#
# Read from the IMAGE rather than from documentation or memory. Skipped, loudly,
# when the image is not present -- an absent image is UNKNOWN, never a pass.
# ---------------------------------------------------------------------------
img="$(q '.services.immich_server.image')"
if docker image inspect "$img" >/dev/null 2>&1; then
  found="$(docker run --rm --network none --entrypoint sh "$img" -c \
    "grep -rho \"IMMICH_MACHINE_LEARNING_URL[^;]\{0,90\}\" /usr/src/app/server/dist 2>/dev/null | head -1" 2>/dev/null)"
  [[ -n "$found" ]] \
    || fail "6: $img does not read IMMICH_MACHINE_LEARNING_URL at all. The override in
the fragment would then be inert and machine learning is unverified."
  case "$found" in
    *immich-machine-learning*) ok "image default: ${found}" ;;
    *) fail "6: the image's fallback changed and is no longer the hyphenated
upstream name: $found. Re-check whether the override is still the right fix." ;;
  esac
else
  ok "UNVERIFIED: $img is not present locally; the image's own default was not read"
fi

# ---------------------------------------------------------------------------
sect "7. mutation: removing the line must fail check 1"
#
# Proves checks 1-3 read the configuration rather than passing by construction.
# ---------------------------------------------------------------------------
MUT="$TMP/mut"
cp -a "$REPO_ROOT" "$MUT" 2>/dev/null || fail "7: could not copy the repository"
grep -v 'IMMICH_MACHINE_LEARNING_URL: ' "$FRAGMENT" > "$MUT/compose/photos/immich.yml" \
  || fail "7: could not write the mutated fragment"
mut_rendered="$(render "$MUT")" || fail "7: the mutated tree does not render"
mut_url="$(jq -r '.services.immich_server.environment.IMMICH_MACHINE_LEARNING_URL // empty' <<< "$mut_rendered")"
[[ -z "$mut_url" ]] \
  || fail "7: the line was removed and the URL is still '$mut_url' -- check 1 is
not reading what it claims to read."
ok "without the line the URL is absent, as check 1 requires"

echo "PASS: $(basename "$0")"
