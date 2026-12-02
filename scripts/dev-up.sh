#!/usr/bin/env bash
# Dev host: bring the whole stack up from the sibling app repos, with hot
# reload (docker-compose.dev.yml). One command, nothing to do by hand after.
#
#   scripts/dev-up.sh                 # the three repos as they are checked out
#   scripts/dev-up.sh <branch>        # first switch them to origin/<branch>
#
# With a branch, this repo and each app repo are fetched and switched to
# `origin/<branch>` (detached) — or to `origin/main` where a repo has no such
# branch. The trees stay there: the dev stack bind-mounts them, so they are
# what keeps running. A repo with uncommitted changes stops the script.
#
# It also does what a first run on a fresh host otherwise fails on: a missing
# edge TLS cert is created self-signed (through sudo; an existing one is never
# touched), and nginx is reloaded once the app containers are up.
#
# ../vision-agent is optional. When it is cloned, its download image is built
# and started too, and /downloads/ serves the agent exe; without it the stack
# is the same minus that.
#
# Layout: ../videonizer, ../vision next to this repo; registry login and .env
# (REGISTRY_URL, IMAGE_PREFIX) already in place. REMOTE overrides the remote
# (default origin).
set -euo pipefail

CERT_ROOT=/appdata/certs/vip
HEALTH_TIMEOUT_S="${HEALTH_TIMEOUT_S:-300}"

main() {
  local infra remote branch="${1:-}"
  infra="$(cd "$(dirname "$0")/.." && pwd)"
  remote="${REMOTE:-origin}"
  [ -f "$infra/.env" ] || { echo "no .env in $infra — cp .env.example .env and fill REGISTRY_URL / IMAGE_PREFIX" >&2; return 1; }
  local apps=(videonizer vision) services=(postgres minio videonizer vision nginx) profile=()
  for app in "${apps[@]}"; do
    [ -d "$infra/../$app/.git" ] || { echo "$infra/../$app is not a git checkout" >&2; return 1; }
  done
  if [ -d "$infra/../vision-agent/.git" ]; then
    apps+=(vision-agent); services+=(vision-agent); profile=(--profile agent)
  else
    echo "no ../vision-agent checkout — starting without the agent download"
  fi

  if [ -n "$branch" ]; then
    local self self_sum
    self="$infra/scripts/$(basename "$0")"
    self_sum="$(cksum < "$self")"
    checkout "$infra" "$remote" "$branch"
    # The checkout may have replaced this script; the steps below must be the
    # new version's, so run that instead of finishing the old one.
    if [ -z "${DEV_UP_REEXEC:-}" ] && [ "$(cksum < "$self")" != "$self_sum" ]; then
      echo "dev-up.sh changed — running the new version"
      DEV_UP_REEXEC=1 exec "$self" "$@"
    fi
    for app in "${apps[@]}"; do
      checkout "$(cd "$infra/../$app" && pwd)" "$remote" "$branch"
    done
  fi
  ensure_certs

  cd "$infra"
  local dc=(docker compose --env-file .env ${profile[@]+"${profile[@]}"} -f docker-compose.yml -f docker-compose.dev.yml)

  step "up (build + migrate)"
  "${dc[@]}" up -d --build

  step "wait for healthy (up to ${HEALTH_TIMEOUT_S}s)"
  local deadline=$((SECONDS + HEALTH_TIMEOUT_S)) pending svc id state
  while :; do
    pending=()
    for svc in "${services[@]}"; do
      id="$("${dc[@]}" ps -q "$svc")"
      state="$([ -n "$id" ] && docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" || echo missing)"
      case "$state" in healthy|running) ;; *) pending+=("$svc=$state") ;; esac
    done
    [ ${#pending[@]} -eq 0 ] && break
    if [ $SECONDS -ge $deadline ]; then
      echo "not healthy: ${pending[*]}" >&2
      "${dc[@]}" ps -a
      return 1
    fi
    sleep 3
  done
  # nginx resolved the app containers' addresses when it started; any that
  # this run recreated have new ones, so it would answer 502 until reloaded.
  step "reload edge nginx"
  "${dc[@]}" exec -T nginx nginx -s reload
  "${dc[@]}" ps

  step "ready"
  echo "web      https://localhost            (self-signed cert: accept the browser warning)"
  echo "backend  http://localhost:8000        (direct, no TLS)"
  if [ ${#profile[@]} -gt 0 ]; then
    echo "agent    https://localhost/downloads/vision-agent.exe"
  fi
  echo "logs     docker compose -f docker-compose.yml -f docker-compose.dev.yml logs -f videonizer"
}

step() { printf '\n== %s\n' "$*"; }

# The base compose mounts the cert tree and refuses to start without it. On a
# dev host a self-signed cert is enough, so make one when there is none.
ensure_certs() {
  local sso="$CERT_ROOT/sso"
  if [ -s "$sso/fullchain.pem" ] && [ -e "$sso/privkey.pem" ] && [ -d "$CERT_ROOT/idp" ]; then
    return 0
  fi
  step "no edge TLS cert under $sso — creating a self-signed one"
  as_root mkdir -p "$sso" "$CERT_ROOT/idp"
  if [ -s "$sso/fullchain.pem" ] && [ -e "$sso/privkey.pem" ]; then
    return 0
  fi
  as_root openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
      -subj '/CN=localhost' \
      -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
      -keyout "$sso/privkey.pem" \
      -out    "$sso/fullchain.pem" \
    || { echo "could not create the cert (openssl 1.1.1+ and sudo are needed)" >&2; return 1; }
  echo "created $sso/{fullchain,privkey}.pem"
}

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }

# Switch <dir> to <remote>/<branch>, or <remote>/main when the repo has no
# such branch. Stops on uncommitted changes, which the switch could clobber.
checkout() {
  local dir="$1" remote="$2" branch="$3" name
  name="$(basename "$dir")"
  if ! git -C "$dir" diff --quiet || ! git -C "$dir" diff --cached --quiet; then
    git -C "$dir" status -s
    echo "$name: uncommitted changes — stopping" >&2
    return 1
  fi
  if ! git -C "$dir" fetch -q "$remote" "$branch" 2>/dev/null; then
    echo "$name: no $remote/$branch — using $remote/main"
    branch=main
    git -C "$dir" fetch -q "$remote" main
  fi
  step "$name: check out $remote/$branch"
  git -C "$dir" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
  git -C "$dir" log --oneline -1
}

main "$@"; exit $?
