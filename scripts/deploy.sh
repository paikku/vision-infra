#!/usr/bin/env bash
# Service host: bring this repo up to date with `origin/main`, keep the images
# now in use under a `prev-<stamp>` tag, note the database revision, pull the
# new app images, restart the app services, wait until they report healthy, and
# reload the edge nginx. Ends by printing the commands that undo the deploy.
#
#   scripts/deploy.sh                # videonizer (+ migrate, loadfiller) and vision,
#                                    # and vision-agent when the registry has its image
#   scripts/deploy.sh vision         # vision only
#
# Uses this repo's .env and the prod override. Registry login already done.
# REMOTE overrides the remote this repo is updated from (default origin).
set -euo pipefail

HEALTH_TIMEOUT_S=240

main() {
  local root remote stamp
  root="$(cd "$(dirname "$0")/.." && pwd)"
  remote="${REMOTE:-origin}"
  stamp="$(date +%Y%m%d-%H%M)"
  cd "$root"
  [ -f .env ] || { echo "no .env in $root" >&2; return 1; }

  step "vision-infra: check out $remote/main"
  if ! git diff --quiet || ! git diff --cached --quiet; then
    git status -s
    echo "local changes in vision-infra — stopping" >&2
    return 1
  fi
  local before self self_sum
  before="$(git rev-parse --short HEAD)"
  self="$root/scripts/$(basename "$0")"
  self_sum="$(cksum < "$self")"
  git fetch "$remote" main
  git checkout --detach "$remote/main"
  echo "vision-infra: $before -> $(git rev-parse --short HEAD)"
  # The checkout may have replaced this script; the steps below must be the
  # new version's, so run that instead of finishing the old one.
  if [ -z "${DEPLOY_REEXEC:-}" ] && [ "$(cksum < "$self")" != "$self_sum" ]; then
    echo "deploy.sh changed — running the new version"
    DEPLOY_REEXEC=1 exec "$self" "$@"
  fi

  # The profile only matters for vision-agent; the services are named anyway.
  local dc=(docker compose --env-file "$root/.env" --profile agent -f docker-compose.yml -f docker-compose.prod.yml)
  local apps=("$@") up=() pull=()
  if [ ${#apps[@]} -eq 0 ]; then
    apps=(videonizer vision)
    # vision-agent is optional: deploy it when its image has been pushed,
    # and leave a stack that never built one as it is.
    local agent_img
    agent_img="$("${dc[@]}" config --images vision-agent | grep '/vision-agent:' | head -1)"
    if docker manifest inspect "$agent_img" >/dev/null 2>&1; then
      apps+=(vision-agent)
    else
      echo "no $agent_img in the registry — skipping vision-agent"
    fi
  fi
  for a in "${apps[@]}"; do
    case "$a" in
      videonizer) up+=(videonizer videonizer-loadfiller); pull+=(videonizer videonizer-migrate videonizer-loadfiller) ;;
      vision) up+=(vision); pull+=(vision) ;;
      vision-agent) up+=(vision-agent); pull+=(vision-agent) ;;
      *) echo "unknown app: $a (videonizer | vision | vision-agent)" >&2; return 1 ;;
    esac
  done

  step "keep current images as :prev-$stamp"
  local kept=()
  # `config --images` also lists the services these depend on; keep the apps'.
  for img in $("${dc[@]}" config --images "${pull[@]}" | grep -E '/(videonizer|vision|vision-agent):' | sort -u); do
    if docker image inspect "$img" >/dev/null 2>&1; then
      docker tag "$img" "${img%:*}:prev-$stamp"
      kept+=("$img")
      echo "$img -> ${img%:*}:prev-$stamp"
    fi
  done

  # Read before the new image migrates the database. The old image refuses to
  # start on a revision it does not know, so a rollback has to go back to this
  # one first. Empty = videonizer is not part of this deploy; "?" = unreadable.
  local db_rev=""
  if [[ " ${kept[*]-} " == */videonizer:* ]]; then
    step "database revision before this deploy"
    db_rev="$("${dc[@]}" run --rm --no-deps -T videonizer-migrate alembic current </dev/null | awk 'NR==1 {print $1}')" || db_rev=""
    db_rev="${db_rev:-?}"
    echo "$db_rev"
  fi

  step "pull: ${pull[*]}"
  "${dc[@]}" pull "${pull[@]}"

  step "up: ${up[*]}"
  # Fails here, not in the wait below, when a migration fails or a service
  # another one depends on never gets healthy.
  if ! "${dc[@]}" up -d "${up[@]}"; then
    rollback_hint "$stamp" "$db_rev" "${up[*]}" ${kept[@]+"${kept[@]}"}
    return 1
  fi

  step "wait for healthy (up to ${HEALTH_TIMEOUT_S}s)"
  local deadline=$((SECONDS + HEALTH_TIMEOUT_S)) pending
  while :; do
    pending=()
    for svc in "${up[@]}"; do
      local id state
      id="$("${dc[@]}" ps -q "$svc")"
      state="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || echo missing)"
      case "$state" in healthy|running) ;; *) pending+=("$svc=$state") ;; esac
    done
    [ ${#pending[@]} -eq 0 ] && break
    if [ $SECONDS -ge $deadline ]; then
      echo "not healthy: ${pending[*]}" >&2
      rollback_hint "$stamp" "$db_rev" "${up[*]}" ${kept[@]+"${kept[@]}"}
      return 1
    fi
    sleep 3
  done
  # nginx resolved the app containers' addresses when it started; the ones
  # just recreated have new addresses, so it would answer 502 until reloaded.
  step "reload edge nginx"
  "${dc[@]}" exec -T nginx nginx -s reload
  "${dc[@]}" ps "${pull[@]}"
  step "done"
  rollback_hint "$stamp" "$db_rev" "${up[*]}" ${kept[@]+"${kept[@]}"}
}

step() { printf '\n== %s\n' "$*"; }

rollback_hint() {
  local stamp="$1" db_rev="$2" services="$3"; shift 3
  [ $# -gt 0 ] || return 0
  local dc="docker compose --env-file $PWD/.env -f docker-compose.yml -f docker-compose.prod.yml"
  echo
  if [ "$db_rev" = "?" ]; then
    echo "The database revision before this deploy could not be read. If this deploy"
    echo "migrated the database, the previous videonizer will not start until it is"
    echo "taken back — while the new image is still in place, run:"
    echo "  $dc run --rm --no-deps videonizer-migrate alembic downgrade <previous revision>"
    echo
  fi
  echo "to roll back (from $PWD, all of it in this order):"
  # First, while the tag is still the new image: only it knows how to undo
  # its migrations. Does nothing when the deploy had none.
  if [ -n "$db_rev" ] && [ "$db_rev" != "?" ]; then
    echo "  $dc run --rm --no-deps videonizer-migrate alembic downgrade $db_rev && \\"
  fi
  for img in "$@"; do echo "  docker tag ${img%:*}:prev-$stamp $img && \\"; done
  echo "  $dc up -d $services && \\"
  echo "  $dc exec nginx nginx -s reload"
  if [ -n "$db_rev" ]; then
    echo "Undoing a migration deletes what was saved in the tables and columns it added."
  fi
}

# Kept on one line: the checkout above can rewrite this very file, and bash
# reads a script as it runs — nothing after main is read from the new file.
main "$@"; exit $?
