#!/usr/bin/env bash
# Dev host: bring the whole stack up from the sibling app repos, with hot
# reload (docker-compose.dev.yml).
#
#   scripts/dev-up.sh                 # the app repos as they are checked out
#   scripts/dev-up.sh <branch>        # first switch them to origin/<branch>
#
# With a branch, each app repo is fetched and its working tree switched to
# `origin/<branch>` (detached) — or to `origin/main` when that repo has no such
# branch. The tree stays there: the dev stack bind-mounts it, so it is what
# keeps running. A repo with uncommitted changes stops the script.
#
# Layout: ../videonizer, ../vision next to this repo; registry login, .env
# (REGISTRY_URL, IMAGE_PREFIX) and the TLS cert under /appdata/certs/vip/sso
# already in place. REMOTE overrides the remote (default origin).
set -euo pipefail

CERT_DIR=/appdata/certs/vip/sso
HEALTH_TIMEOUT_S="${HEALTH_TIMEOUT_S:-300}"

main() {
  local infra remote branch="${1:-}"
  infra="$(cd "$(dirname "$0")/.." && pwd)"
  remote="${REMOTE:-origin}"
  [ -f "$infra/.env" ] || { echo "no .env in $infra — cp .env.example .env and fill REGISTRY_URL / IMAGE_PREFIX" >&2; return 1; }
  check_certs

  for app in videonizer vision; do
    [ -d "$infra/../$app/.git" ] || { echo "$infra/../$app is not a git checkout" >&2; return 1; }
    if [ -n "$branch" ]; then checkout "$(cd "$infra/../$app" && pwd)" "$remote" "$branch"; fi
  done

  cd "$infra"
  local dc=(docker compose --env-file .env -f docker-compose.yml -f docker-compose.dev.yml)

  step "up (build + migrate)"
  "${dc[@]}" up -d --build

  step "wait for healthy (up to ${HEALTH_TIMEOUT_S}s)"
  local deadline=$((SECONDS + HEALTH_TIMEOUT_S)) pending svc id state
  while :; do
    pending=()
    for svc in postgres minio videonizer vision nginx; do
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
  echo "logs     docker compose -f docker-compose.yml -f docker-compose.dev.yml logs -f videonizer"
}

step() { printf '\n== %s\n' "$*"; }

# compose-up fails late and tersely on a missing cert; say what to do instead.
check_certs() {
  if [ -s "$CERT_DIR/fullchain.pem" ] && [ -e "$CERT_DIR/privkey.pem" ] && [ -d /appdata/certs/vip/idp ]; then
    return 0
  fi
  cat >&2 <<MSG
TLS cert for the edge nginx is not in place. For a dev host, a self-signed one will do:

  sudo mkdir -p $CERT_DIR /appdata/certs/vip/idp
  sudo openssl req -x509 -nodes -newkey rsa:2048 -days 365 \\
      -subj '/CN=localhost' \\
      -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \\
      -keyout $CERT_DIR/privkey.pem \\
      -out    $CERT_DIR/fullchain.pem
MSG
  return 1
}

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
