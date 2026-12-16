#!/usr/bin/env bash
set -uo pipefail

# What the ImmichFrame container is and is not given, asserted against the
# RENDERED compose configuration rather than the fragment's text, and the
# healthcheck EXECUTED rather than read.
#
# Two defects this pins, both measured:
#
#   * `$line` in a compose healthcheck is interpolated by compose itself. The
#     probe then runs `case "" in …`, never matches, and the container is
#     permanently unhealthy -- while the fragment looks correct and
#     `docker run --health-cmd` with the same string passes. It must be
#     `$$line`, as compose/photos/immich.yml already does for `$$user`.
#   * every path of this application answers HTTP 200 with the single-page-app
#     shell -- `/`, `/admin`, `/health`, `/healthz`, `/api/health` and an
#     invented path, measured against v1.0.40.0. A probe that accepts a 200
#     therefore accepts a broken frame, so the check requires a JSON body from
#     a real controller.
#
# Hermetic apart from `docker compose config`, which renders and does not run.

fail() { echo "FAIL: $*" >&2; exit 1; }
sect() { echo "== $* =="; }
ok() { echo "   $*"; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FRAGMENT="$REPO_ROOT/compose/photos/immichframe.yml"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

command -v docker >/dev/null 2>&1 || fail "docker is unavailable"
docker compose version >/dev/null 2>&1 || fail "the Docker Compose plugin is unavailable"
command -v jq >/dev/null 2>&1 || fail "jq is unavailable"

cd "$REPO_ROOT"
args=(-f compose/base.yml)
while IFS= read -r f; do args+=(-f "$f"); done \
  < <(find compose -name '*.yml' -not -path 'compose/base.yml' -not -path '*/traefik/*' | sort)
rendered="$(env -i PATH="$PATH" HOME="${HOME:-/nonexistent}" \
  docker compose --project-directory "$REPO_ROOT" --env-file config/ci.env \
  "${args[@]}" config --format json 2>/dev/null)" \
  || fail "the compose fragments do not render"
printf '%s' "$rendered" > "$TMP/rendered.json"
jq -e '.services.immichframe' "$TMP/rendered.json" >/dev/null \
  || fail "immichframe is absent from the rendered configuration; ENABLE_IMMICHFRAME is not set in config/ci.env"

svc() { jq -r "$1" "$TMP/rendered.json"; }

# ---------------------------------------------------------------------------
sect "1. the image is pinned by tag AND by immutable digest"
# ---------------------------------------------------------------------------
image="$(svc '.services.immichframe.image')"
[[ "$image" == *"@sha256:"* ]] \
  || fail "1: $image carries no digest -- a retagged upstream release would change what runs"
[[ "$image" =~ :v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?@sha256:[0-9a-f]{64}$ ]] \
  || fail "1: $image is not <name>:<version>@sha256:<64 hex>"
[[ "$image" == ghcr.io/immichframe/immichframe:* ]] \
  || fail "1: $image is not the official ghcr.io/immichframe/immichframe image"
ok "${image##*/}"

# ---------------------------------------------------------------------------
sect "2. nothing is published to a host port"
# ---------------------------------------------------------------------------
nports="$(svc '(.services.immichframe.ports // []) | length')"
[[ "$nports" == "0" ]] || fail "2: $nports host port mapping(s); the only way in must be Traefik on :443"
ok "no ports; reachable through Traefik only"

# ---------------------------------------------------------------------------
sect "3. the originals, the database and the docker socket are all absent"
# ---------------------------------------------------------------------------
mounts="$(svc '[.services.immichframe.volumes[]? | .source] | join(" ")')"
for forbidden in /srv/data/immich /var/run/docker.sock /var/lib/docker; do
  [[ "$mounts" == *"$forbidden"* ]] \
    && fail "3: $forbidden is mounted into the frame"
done
env_json="$(svc '.services.immichframe.environment')"
for forbidden in DB_PASSWORD DB_HOSTNAME POSTGRES JWT_SECRET IMMICH_DB; do
  grep -q "$forbidden" <<< "$env_json" \
    && fail "3: the frame's environment carries $forbidden"
done
ok "no library mount, no socket, no database credential"

# ---------------------------------------------------------------------------
sect "4. every bind mount is read-only, and the root filesystem is too"
# ---------------------------------------------------------------------------
rw="$(svc '[.services.immichframe.volumes[]? | select(.read_only != true) | .target] | join(" ")')"
[[ -z "$rw" ]] || fail "4: writable mount(s):$rw"
[[ "$(svc '.services.immichframe.read_only')" == "true" ]] \
  || fail "4: the root filesystem is writable"
# A read-only root needs the two tmpfs paths, or the app cannot start.
tmpfs="$(svc '[.services.immichframe.tmpfs[]?] | join(" ")')"
[[ "$tmpfs" == *"/tmp"* ]] || fail "4: /tmp is not a tmpfs, which a read-only root requires"
[[ "$tmpfs" == *".aspnet"* ]] \
  || fail "4: the ASP.NET DataProtection directory is not a tmpfs; a read-only root breaks its key ring"
ok "read-only root, read-only config mount, /tmp and the key ring on tmpfs"

# ---------------------------------------------------------------------------
sect "5. the config comes from the secrets directory, not from the repository"
# ---------------------------------------------------------------------------
cfg_src="$(svc '[.services.immichframe.volumes[]? | select(.target == "/app/Config") | .source] | first')"
[[ -n "$cfg_src" && "$cfg_src" != "null" ]] || fail "5: nothing is mounted at /app/Config"
case "$cfg_src" in
  "$REPO_ROOT"*) fail "5: /app/Config is bound to $cfg_src, inside the repository -- Settings.json carries the API key and must never be tracked" ;;
esac
[[ "$(svc '.services.immichframe.environment.IMMICHFRAME_CONFIG_SOURCE')" == "file" ]] \
  || fail "5: IMMICHFRAME_CONFIG_SOURCE is not 'file', so the /admin UI is enabled -- upstream documents that it shows stored Immich API keys in plain text to any logged-in admin"
ok "file mode, config outside the repository, admin UI disabled"

# ---------------------------------------------------------------------------
sect "6. least network membership that still routes and still reaches Immich"
# ---------------------------------------------------------------------------
nets="$(svc '[.services.immichframe.networks | keys[]] | sort | join(" ")')"
[[ "$nets" == "domum-internal domum-proxy" ]] \
  || fail "6: networks are '$nets', expected exactly 'domum-internal domum-proxy'"
ok "domum-proxy (Traefik) + domum-internal (immich_server); nothing else"

# ---------------------------------------------------------------------------
sect "7. the Traefik route matches the conventions the other nine use"
# ---------------------------------------------------------------------------
lab() { svc ".services.immichframe.labels[\"$1\"]"; }
[[ "$(lab traefik.enable)" == "true" ]] || fail "7: the router is not enabled"
[[ "$(lab traefik.docker.network)" == "domum-proxy" ]] \
  || fail "7: traefik.docker.network is not domum-proxy, which the docker provider is pinned to"
[[ "$(lab traefik.http.routers.immichframe.entrypoints)" == "websecure" ]] \
  || fail "7: the router is not on the websecure entrypoint"
[[ "$(lab traefik.http.routers.immichframe.tls.certresolver)" == "cf" ]] \
  || fail "7: the router does not use the cf certificate resolver, so it would serve Traefik's self-signed default"
[[ "$(lab traefik.http.routers.immichframe.middlewares)" == *"securityHeaders@file"* ]] \
  || fail "7: the shared securityHeaders middleware is not applied"
[[ "$(lab traefik.http.services.immichframe.loadbalancer.server.port)" == "8080" ]] \
  || fail "7: the upstream port is not 8080"
rule="$(lab traefik.http.routers.immichframe.rule)"
[[ "$rule" == 'Host(`frame.example.test`)' ]] \
  || fail "7: the rule is $rule; it must come from IMMICHFRAME_HOST (config/ci.env sets frame.example.test)"
ok "websecure + cf resolver + securityHeaders, upstream :8080, host from IMMICHFRAME_HOST"

# ---------------------------------------------------------------------------
sect "8. resource limits and bounded logs are declared"
# ---------------------------------------------------------------------------
[[ "$(svc '.services.immichframe.mem_limit')" != "null" ]] || fail "8: no memory limit"
[[ "$(svc '.services.immichframe.cpus')" != "null" ]] || fail "8: no CPU limit"
[[ "$(svc '.services.immichframe.pids_limit')" != "null" ]] || fail "8: no PID limit"
# There is no /etc/docker/daemon.json on this host, so json-file is unbounded
# unless the service says otherwise.
[[ "$(svc '.services.immichframe.logging.options["max-size"]')" != "null" ]] \
  || fail "8: no log size bound, and the daemon sets no global default"
[[ "$(svc '.services.immichframe.restart')" == "unless-stopped" ]] \
  || fail "8: the restart policy is not unless-stopped"
ok "memory, CPU, PIDs, log size and restart policy all declared"

# ---------------------------------------------------------------------------
sect "9. THE COMPOSE INTERPOLATION TRAP: the probe uses \$\$resp, not \$resp"
# ---------------------------------------------------------------------------
# Read the FRAGMENT, not the rendered output: compose re-escapes `$` on the way
# out, so the rendered form cannot distinguish the correct source from the
# broken one.
grep -q 'case "\$\$resp" in' "$FRAGMENT" \
  || fail "9: the healthcheck does not use \$\$resp; compose would interpolate a single \$ to the empty string and the probe would never match"
grep -qE 'case "\$[a-z]+" in' "$FRAGMENT" \
  && fail "9: the healthcheck contains a single-\$ variable, which compose interpolates away"
grep -q 'read -r -t 10 -d ""' "$FRAGMENT" \
  || fail "9: the healthcheck reads line-at-a-time; it must read to EOF or it drops a body with no trailing newline"
# And compose must render it without complaining about an unset variable.
warnings="$(env -i PATH="$PATH" HOME="${HOME:-/nonexistent}" \
  docker compose --project-directory "$REPO_ROOT" --env-file config/ci.env \
  "${args[@]}" config -q 2>&1 || true)"
grep -qi 'variable is not set' <<< "$warnings" \
  && fail "9: compose reports an unset variable while rendering: $warnings"
ok "\$\$resp in the fragment, reads to EOF, and compose renders with no unset-variable warning"

# ---------------------------------------------------------------------------
sect "10. the probe is EXECUTED: a JSON body passes, a 200 shell does not"
# ---------------------------------------------------------------------------
# The probe body is pure bash over /dev/tcp precisely because the image ships no
# curl, wget, nc, python or busybox, so it can be run right here against two
# controlled servers. That is the only way to tell "accepts the real answer"
# from "accepts anything".
probe_body="$(jq -r '.services.immichframe.healthcheck.test[-1]' "$TMP/rendered.json" \
  | sed 's/\$\$/\$/g')"
[[ -n "$probe_body" && "$probe_body" != "null" ]] || fail "10: could not extract the probe body"

# A TCP server in python3 rather than nc: netcat-traditional and netcat-openbsd
# disagree about -q and -N, and a test that depends on which netcat a host
# happens to have is not a test.
#
# The KERNEL chooses the port -- bind to 0 and report back what it got. Picking
# one at random collides, and a collision here failed as "the probe REJECTED a
# real JSON body", which accuses the code under test of a fault the fixture
# committed. CI run 49706542300 failed exactly that way while the identical
# test had passed on the commit before it. A flaky test that lies about the
# subject is worse than no test.
#
# It also serves in a LOOP rather than once: a single accept() is consumed by
# any stray connection, and then the real probe meets a closed socket.
SERVER_PY="$TMP/serve.py"
cat > "$SERVER_PY" <<'PYEOF'
import socket, sys, threading
body = sys.argv[1].encode(); ready = sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(8); s.settimeout(60)
# The port goes into the readiness file, so the test learns it from the kernel
# instead of guessing it.
with open(ready + ".tmp", "w") as fh:
    fh.write(str(s.getsockname()[1]))
import os; os.rename(ready + ".tmp", ready)   # atomic: never a half-written port
def serve(c):
    try:
        c.recv(8192)
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                  b"Connection: close\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
    except OSError:
        pass
    finally:
        try: c.close()
        except OSError: pass
while True:
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    threading.Thread(target=serve, args=(c,), daemon=True).start()
PYEOF

SERVER_PIDS=()
serve_http() {  # $1 = body; echoes the port the kernel assigned
  local flag="$TMP/ready.$RANDOM$RANDOM" i
  rm -f "$flag"
  python3 -I "$SERVER_PY" "$1" "$flag" >/dev/null 2>&1 &
  SERVER_PIDS+=("$!")
  for i in $(seq 1 200); do
    if [[ -s "$flag" ]]; then cat "$flag"; return 0; fi
    sleep 0.1
  done
  fail "10: the fixture server never reported a listening port"
}
stop_servers() {
  local pid
  for pid in "${SERVER_PIDS[@]:-}"; do [[ -n "$pid" ]] && kill "$pid" 2>/dev/null; done
}
trap 'stop_servers; rm -rf -- "$TMP"' EXIT

run_probe() {  # $1 = port; prints what the probe saw, for a failure that explains itself
  bash -c "${probe_body//8080/$1}" 2>&1
}

port_json="$(serve_http '{"interval":45,"showClock":true}')"
if ! out="$(run_probe "$port_json")"; then
  fail "10: the probe REJECTED a real /api/Config JSON body on port $port_json. It said: ${out:-<nothing>}"
fi
ok "a JSON body with \"interval\" -> healthy"

# A 200 is not evidence. Every unknown path on this image answers 200 with this
# shell, so a probe that accepts it reports healthy for a broken frame.
port_spa="$(serve_http '<!doctype html><html><head><title>ImmichFrame</title></head></html>')"
run_probe "$port_spa" >/dev/null 2>&1 \
  && fail "10: the probe ACCEPTED the single-page-app shell -- a 200 is not evidence"
ok "a 200 carrying the SPA shell -> unhealthy, which is the point"

# A port nothing is listening on. Taken from the kernel too: a guessed number
# might be in use, and the probe would then be right to succeed.
port_dead="$(python3 -I -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); p=s.getsockname()[1]; s.close(); print(p)')"
run_probe "$port_dead" >/dev/null 2>&1 && fail "10: the probe ACCEPTED a closed port $port_dead"
ok "nothing listening -> unhealthy"

stop_servers
echo "OK: the ImmichFrame container's contract holds and its health probe discriminates"
