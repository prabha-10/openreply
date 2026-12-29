#!/usr/bin/env bash
# Runs on the server. Builds one release of OpenReply, switches to it, and goes
# back to the previous one if the new one is not healthy.
#
#   bash scripts/deploy-server.sh /data/workspace/openreply/releases/<commit>
#
# .github/workflows/deploy.yml uploads the release and calls this. Its output
# ends up in the Actions log, which is public on a public repo, so it never
# prints settings or container logs.

set -euo pipefail

release=$(realpath "${1:?usage: deploy-server.sh RELEASE_DIR}")
base=$(realpath "${OPENREPLY_BASE:-/data/workspace/openreply}")
project="${OPENREPLY_PROJECT:-openreply}"
env_file="$base/.env"
failure_log="$base/last-failure.log"

image=openreply-app:local # the name docker-compose.app.yml uses
previous=openreply-app:previous
health_url=http://127.0.0.1:3000/api/health
gateway_url=http://127.0.0.1:8080/
server_file=deploy/docker-compose.server.yml

say() { echo "[deploy] $*"; }
fail() {
  say "FAILED: $*" >&2
  exit 1
}

compose() {
  local files=(-f docker-compose.yml -f docker-compose.app.yml)
  # Releases from before the gateway don't have this file.
  if [ -f "$server_file" ]; then files+=(-f "$server_file"); fi
  docker compose -p "$project" "${files[@]}" "$@"
}

# The gateway must be up, and must turn away a request without the secret.
gateway_ok() {
  [ -f "$server_file" ] || return 0
  [ "$(curl -sS -m 10 -o /dev/null -w '%{http_code}' "$gateway_url" 2>/dev/null)" = 403 ]
}

worker_restarts() {
  docker inspect -f '{{.RestartCount}}' "$(compose ps -aq worker)" 2>/dev/null || echo 0
}

start() {
  local worker restarts
  worker=$(compose ps -aq worker)
  restarts=$(worker_restarts)
  compose up -d --no-build --remove-orphans || return 1
  # A new container starts counting at 0.
  [ "$(compose ps -aq worker)" = "$worker" ] || restarts=0
  # The worker's last heartbeat stays in Redis for two minutes. Remove it, so
  # that only a worker that is running now can pass the check.
  compose exec -T redis redis-cli DEL health:worker:dm >/dev/null || return 1
  for _ in $(seq 1 90); do
    # Docker keeps restarting a worker that crashes, so waiting won't help.
    [ $(($(worker_restarts) - restarts)) -lt 3 ] || return 1
    # 200 only when the database, Redis, the queue and the worker are all fine.
    if curl -fsS -m 10 -o /dev/null "$health_url" 2>/dev/null && gateway_ok; then
      return 0
    fi
    sleep 2
  done
  return 1
}

free_kb() { df --output=avail -k /var/lib/docker | tail -n 1; }

# Runs after every build, also a failed one. Keeps the last three releases and
# the current and previous image. The build cache would save a minute per deploy,
# but it takes 3 GB of a 16 GB disk.
clean_up() {
  find "$base/releases" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' |
    sort -rn | tail -n +4 | cut -d' ' -f2- |
    grep -vxF "$(readlink "$base/current" || true)" | xargs -r -d '\n' rm -rf --
  # Only this app's images: Compose labels what it builds.
  docker image prune -f --filter "label=com.docker.compose.project=$project" >/dev/null
  docker builder prune -af >/dev/null
} 2>/dev/null

# A cleanup problem must not change the result of the deploy.
finish() {
  local status=$?
  clean_up || true
  exit "$status"
}

# --- Checks -----------------------------------------------------------------

exec 9>"$base/.deploy.lock"
flock -n 9 || fail "another deploy is running"

[ -f "$env_file" ] || fail "$env_file does not exist; create it first"
for name in NEXTAUTH_URL NEXTAUTH_SECRET CRON_SECRET ENCRYPTION_KEY ORIGIN_SECRET; do
  grep -Eq "^$name=.+" "$env_file" || fail "$name is not set in $env_file"
done
if grep -Eq '^(ENCRYPTION_KEY=0123456789abcdef|NEXTAUTH_SECRET=replace-with|CRON_SECRET=replace-with)' "$env_file"; then
  fail "$env_file still has an example secret from .env.example"
fi

# Once sign-in emails work, an empty list lets anyone create an account.
if grep -Eq '^(RESEND_API_KEY|EMAIL_SERVER)=.+' "$env_file" && ! grep -Eq '^ALLOWED_EMAILS=.+' "$env_file"; then
  fail "sign-in emails are set up, but ALLOWED_EMAILS in $env_file is empty"
fi

# --- Build ------------------------------------------------------------------

cd "$release"
touch .
ln -sfn "$env_file" .env

# A build needs about 4.3 GB until the clean-up after it.
min_free_kb=$((5 * 1024 * 1024))
if [ "$(free_kb)" -lt "$min_free_kb" ]; then
  say "low disk space; cleaning up first"
  clean_up || true
  sleep 5 # Docker frees the space a moment later
fi
[ "$(free_kb)" -ge "$min_free_kb" ] || fail "less than 5 GB of disk space is free"

# The running app is not touched until the build has succeeded.
if docker image inspect "$image" >/dev/null 2>&1; then
  docker tag "$image" "$previous"
fi
trap finish EXIT

say "building $(basename "$release")"
compose --progress plain build web || fail "the build failed; the running app was not changed"

# --- Switch -----------------------------------------------------------------

say "starting"
if ! start; then
  (umask 077 && compose logs --no-color --tail 300 >"$failure_log" 2>&1) || true
  say "the new version is not healthy; its logs are in $failure_log on the server" >&2
  if [ -e "$base/current" ] && docker image inspect "$previous" >/dev/null 2>&1; then
    say "going back to the previous version" >&2
    docker tag "$previous" "$image"
    cd "$base/current"
    start || fail "the previous version is not healthy either"
    fail "the previous version is running again"
  fi
  fail "there is no previous version to go back to"
fi
ln -sfn "$release" "$base/current"

# The files Cloudflare Pages serves, from the same build that is now running.
staging=$(mktemp -d)
mkdir "$staging/_next"
container=$(docker create "$image")
docker cp -q "$container:/app/public/." "$staging/"
docker cp -q "$container:/app/.next/static" "$staging/_next/static"
docker rm "$container" >/dev/null
tar -czf "$base/static.tgz" -C "$staging" .
rm -rf "$staging"

say "done: $(basename "$release") is running"
