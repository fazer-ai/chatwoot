#!/usr/bin/env bash
# Chatwoot fazer.ai on one server, with no Coolify: install, update, backup and restore.
#
#   chatwoot.sh install [--edition free|pro] [--version TAG] [--domain HOST] [--email EMAIL] [--tls internal] [--no-start]
#   chatwoot.sh update  [--version TAG] [--no-backup]
#   chatwoot.sh backup
#   chatwoot.sh restore FILE [--yes]
#   chatwoot.sh version
#
# Every command takes --dir (default ~/chatwoot), the folder that holds compose.yaml, Caddyfile and .env.
#
# The stack: Rails, Sidekiq (with the WhatsApp connector the image carries), PostgreSQL with pgvector,
# Redis and Caddy, which serves the domain over HTTPS with a Let's Encrypt certificate.
#
# Editions: Free runs the public image ghcr.io/fazer-ai/chatwoot (tags vX.Y.Z-fazer-ai.N). Pro runs
# harbor.fazer.ai/chatwoot/fazer-ai/chatwoot-pro (tags vX.Y.Z-fazer-ai-pro.N) and needs, before install,
# the `docker login harbor.fazer.ai` that app.fazer.ai shows on the license card.
#
# The image always runs a version tag, never latest. Without --version, install and update take the
# newest release of the edition. Guide: docker/README-script-deploy.md of fazer-ai/chatwoot.

set -euo pipefail

SCRIPT_VERSION="1"
FREE_IMAGE="ghcr.io/fazer-ai/chatwoot"
PRO_IMAGE="harbor.fazer.ai/chatwoot/fazer-ai/chatwoot-pro"
PRO_REGISTRY="harbor.fazer.ai"
PRO_REPOSITORY="chatwoot/fazer-ai/chatwoot-pro"
GITHUB_API="${CHATWOOT_SH_GITHUB_API:-https://api.github.com}"
GITHUB_WEB="${CHATWOOT_SH_GITHUB_WEB:-https://github.com}"
SECRETS="POSTGRES_PASSWORD REDIS_PASSWORD SECRET_KEY_BASE"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}
say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }

# NOTE: stdin is never handed to docker: a `docker compose exec` that read it would swallow input meant
# for this script (or the script itself, when it is piped).
dc() { docker compose "$@" </dev/null; }

usage() {
  sed -n '4,10p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

# --- .env ---------------------------------------------------------------------------------------------

# NOTE: the value of KEY in FILE, from the last `KEY=` line; empty when there is none.
env_get() {
  local key=$1 file=${2:-.env}
  test -f "$file" || return 0
  awk -v k="$key" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }' "$file"
}

# NOTE: sets KEY in FILE, replacing the first `KEY=` line and dropping later ones, through a copy that
# keeps mode 600.
env_set() {
  local key=$1 value=$2 file=${3:-.env} tmp
  touch "$file"
  tmp=$(mktemp "$file.XXXXXX")
  KEY="$key" VALUE="$value" awk '
    BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VALUE"] }
    index($0, k "=") == 1 { if (!done) { print k "=" v; done = 1 } next }
    { print }
    END { if (!done) print k "=" v }
  ' "$file" >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

# --- Checks -------------------------------------------------------------------------------------------

need() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed on this server"
  done
}

check_docker() {
  command -v docker >/dev/null 2>&1 ||
    die "Docker is not installed on this server (https://docs.docker.com/engine/install/)"
  docker info >/dev/null 2>&1 </dev/null ||
    die "Docker is not running, or this user cannot use it (run as root, or join the docker group)"
  local v
  v=$(docker compose version --short 2>/dev/null </dev/null) ||
    die "the Docker Compose plugin is not installed (apt install docker-compose-v2 on Ubuntu, or docker-compose-plugin from Docker's repository)"
  v=${v#v}
  local major=${v%%.*} rest=${v#*.}
  local minor=${rest%%.*}
  if test "$major" -lt 2 2>/dev/null || { test "$major" -eq 2 && test "$minor" -lt 24; }; then
    die "Docker Compose $v is older than 2.24"
  fi
}

edition_of_tag() {
  case $1 in
    *-fazer-ai-pro.*) say pro ;;
    *-fazer-ai.*) say free ;;
    *) say "" ;;
  esac
}

check_tag() {
  local tag=$1 edition=$2
  case $edition in
    free) printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+-fazer-ai\.[0-9]+(\.[0-9]+)?$' ||
      die "a Free version looks like v4.20.3-fazer-ai.162, not \"$tag\"" ;;
    pro) printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+-fazer-ai-pro\.[0-9]+(\.[0-9]+)?$' ||
      die "a Pro version looks like v4.20.3-fazer-ai-pro.182, not \"$tag\"" ;;
    *) die "unknown edition $edition" ;;
  esac
}

check_domain() {
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z0-9-]+$' ||
    die "the domain is the host alone, like chat.example.com, with no https:// and no path"
}

check_email() {
  printf '%s' "$1" | grep -Eq '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' ||
    die "\"$1\" is not an email address"
}

# --- Versions -----------------------------------------------------------------------------------------

# NOTE: the newest release of the Free edition, from the public fork's releases.
latest_free() {
  need curl
  local tag
  tag=$(curl -fsSL --retry 3 "$GITHUB_API/repos/fazer-ai/chatwoot/releases/latest" |
    grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/') || true
  # NOTE: the API is rate limited per IP; the release page's redirect is not, and names the same tag.
  if test -z "$tag"; then
    tag=$(curl -fsS --retry 3 -o /dev/null -w '%{redirect_url}' "$GITHUB_WEB/fazer-ai/chatwoot/releases/latest" |
      sed -n 's|.*/releases/tag/||p') || true
  fi
  test -n "$tag" || die "could not read the newest Free release from GitHub: pass --version"
  check_tag "$tag" free
  say "$tag"
}

# NOTE: the newest Pro tag in Harbor, read with the credential of the `docker login harbor.fazer.ai`
# this user already ran. A credential kept by a helper (Docker Desktop) is not readable here, so the
# answer is to pass --version.
latest_pro() {
  need curl
  local cfg=${DOCKER_CONFIG:-$HOME/.docker}/config.json auth token tags tag
  test -f "$cfg" || die "no docker login for $PRO_REGISTRY: run the docker login that app.fazer.ai shows on the license card"
  auth=$(tr -d '\n' <"$cfg" | sed -n "s/.*\"$PRO_REGISTRY\"[^}]*\"auth\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p")
  test -n "$auth" || die "could not read the docker login for $PRO_REGISTRY from $cfg: pass --version (the version app.fazer.ai shows)"
  token=$(curl -fsS --retry 3 -H "Authorization: Basic $auth" \
    "https://$PRO_REGISTRY/service/token?service=harbor-registry&scope=repository:$PRO_REPOSITORY:pull" |
    sed -n 's/.*"token":[[:space:]]*"\([^"]*\)".*/\1/p') || true
  test -n "$token" || die "$PRO_REGISTRY refused the docker login of this user: run the docker login that app.fazer.ai shows again"
  tags=$(curl -fsS --retry 3 -H "Authorization: Bearer $token" "https://$PRO_REGISTRY/v2/$PRO_REPOSITORY/tags/list?n=10000" |
    grep -oE '"v[0-9]+\.[0-9]+\.[0-9]+-fazer-ai-pro\.[0-9]+(\.[0-9]+)?"' | tr -d '"') || true
  tag=$(newest_tag "$tags")
  test -n "$tag" || die "no Pro version found in $PRO_REGISTRY: pass --version"
  say "$tag"
}

# NOTE: the highest vX.Y.Z-<suffix>.N[.P] of a list, compared number by number (a .P hotfix of N
# comes after N).
newest_tag() {
  printf '%s\n' "$1" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-[a-z-]+\.[0-9]+(\.[0-9]+)?$' |
    awk '{ t = $0; sub(/^v/, "", t); split(t, p, /[-.]/); n = split(t, q, "."); hot = 0
           if (match($0, /\.[0-9]+\.[0-9]+$/) && n > 4) hot = q[n]
           build = $0; sub(/^.*-[a-z-]+\./, "", build); sub(/\..*$/, "", build)
           print p[1], p[2], p[3], build, hot, $0 }' |
    sort -k1,1n -k2,2n -k3,3n -k4,4n -k5,5n | tail -n 1 | awk '{ print $6 }'
}

latest_of() {
  case $1 in
    free) latest_free ;;
    pro) latest_pro ;;
  esac
}

# --- Files --------------------------------------------------------------------------------------------

write_compose() {
  cat >"$1" <<'YAML'
# Written by deploy/chatwoot.sh. Put your changes in compose.override.yaml, never here: an update
# rewrites this file and refuses to run while it differs from the one it wrote.
x-chatwoot: &chatwoot
  image: ${CHATWOOT_IMAGE:?}:${CHATWOOT_VERSION:?}
  restart: always
  volumes:
    - storage:/app/storage
  depends_on:
    postgres:
      condition: service_healthy
    redis:
      condition: service_healthy
  environment:
    NODE_ENV: production
    RAILS_ENV: production
    INSTALLATION_ENV: docker
    DEFAULT_LOCALE: ${DEFAULT_LOCALE:-pt_BR}
    RAILS_LOG_TO_STDOUT: "true"
    LOG_LEVEL: ${LOG_LEVEL:-info}
    FRONTEND_URL: https://${DOMAIN:?}
    INTERNAL_HOST_URL: http://rails:3000
    POSTGRES_HOST: postgres
    POSTGRES_PORT: "5432"
    POSTGRES_USERNAME: postgres
    POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}
    POSTGRES_DATABASE: chatwoot_production
    SECRET_KEY_BASE: ${SECRET_KEY_BASE:?}
    REDIS_URL: redis://redis:6379
    REDIS_PASSWORD: ${REDIS_PASSWORD:?}
    MAILER_SENDER_EMAIL: ${MAILER_SENDER_EMAIL:-}
    RESEND_API_KEY: ${RESEND_API_KEY:-}
    SMTP_ADDRESS: ${SMTP_ADDRESS:-}
    SMTP_PORT: ${SMTP_PORT:-587}
    SMTP_USERNAME: ${SMTP_USERNAME:-}
    SMTP_PASSWORD: ${SMTP_PASSWORD:-}
    FAZER_AI_HUB_URL: ${FAZER_AI_HUB_URL:-https://hub.fazerai.com}

services:
  rails:
    <<: *chatwoot
    entrypoint: docker/entrypoints/rails.sh
    command: ["bundle", "exec", "rails", "s", "-p", "3000", "-b", "0.0.0.0"]
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:3000/api >/dev/null"]
      interval: 15s
      timeout: 10s
      retries: 10
      start_period: 600s

  sidekiq:
    <<: *chatwoot
    entrypoint: docker/entrypoints/sidekiq.sh
    command: ["bundle", "exec", "sidekiq", "-C", "config/sidekiq.yml"]
    healthcheck:
      # NOTE: the entrypoint's own argv carries the word sidekiq while it waits for the schema.
      test: ["CMD-SHELL", "ps aux | grep '[s]idekiq [0-9]' >/dev/null"]
      interval: 15s
      timeout: 10s
      retries: 10
      start_period: 300s
    depends_on:
      rails:
        condition: service_healthy

  postgres:
    image: ghcr.io/fazer-ai/pgvector:16
    restart: always
    volumes:
      - postgres:/var/lib/postgresql/data
    environment:
      POSTGRES_DB: chatwoot_production
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -h 127.0.0.1 -U postgres -d chatwoot_production"]
      interval: 10s
      timeout: 5s
      retries: 30

  redis:
    image: redis:7-alpine
    restart: always
    command: ["sh", "-c", "exec redis-server --requirepass \"$$REDIS_PASSWORD\""]
    environment:
      REDIS_PASSWORD: ${REDIS_PASSWORD:?}
    volumes:
      - redis:/data
    healthcheck:
      test: ["CMD-SHELL", "redis-cli -a \"$$REDIS_PASSWORD\" --no-auth-warning ping | grep -q PONG"]
      interval: 10s
      timeout: 5s
      retries: 30

  caddy:
    image: caddy:2-alpine
    restart: always
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    environment:
      DOMAIN: ${DOMAIN:?}
      CADDY_TLS: ${CADDY_TLS:?}
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
    depends_on:
      - rails

volumes:
  storage:
  postgres:
  redis:
  caddy_data:
  caddy_config:
YAML
}

write_caddyfile() {
  cat >"$1" <<'CADDY'
# Written by deploy/chatwoot.sh. CADDY_TLS in .env is the email Let's Encrypt writes to about the
# certificate, or `internal` for a certificate of Caddy's own authority (a test without public DNS).
{$DOMAIN} {
	tls {$CADDY_TLS}
	encode gzip
	reverse_proxy rails:3000
}
CADDY
}

file_sum() { cksum <"$1" | awk '{ print $1 "-" $2 }'; }

# --- Running ------------------------------------------------------------------------------------------

in_dir() {
  test -d "$DIR" || die "$DIR does not exist (pass --dir with the folder of your installation)"
  cd "$DIR"
  test -f compose.yaml && test -f .env || die "$DIR has no compose.yaml and .env of this script"
  test -n "$(env_get CHATWOOT_IMAGE)" || die "$DIR/.env names no CHATWOOT_IMAGE: this folder was not installed by this script"
  # NOTE: a variable exported in the shell wins over .env in every docker compose call.
  local k
  for k in CHATWOOT_IMAGE CHATWOOT_VERSION DOMAIN COMPOSE_PROJECT_NAME COMPOSE_FILE $SECRETS; do
    if printenv "$k" >/dev/null && test "$(printenv "$k")" != "$(env_get "$k")"; then
      die "$k is exported in this shell with a value other than the one in $DIR/.env: unset it (unset $k) and run again"
    fi
  done
}

pull_images() {
  local images failed="" i
  images=$(dc config --images) || die "docker compose config failed with this .env"
  for i in $images; do
    docker image inspect "$i" >/dev/null 2>&1 </dev/null && continue
    say "pulling $i"
    docker pull -q "$i" >/dev/null </dev/null || failed="$failed $i"
  done
  test -z "$failed" || case $failed in
    *"$PRO_REGISTRY"/*) die "could not pull$failed: run the docker login that app.fazer.ai shows on the license card first, and check the version" ;;
    *) die "could not pull$failed" ;;
  esac
}

# NOTE: the first start runs every migration of an empty database, which takes minutes on a small
# server; the rails healthcheck allows ten.
start() {
  dc up -d --wait --wait-timeout "${CHATWOOT_SH_WAIT:-900}" --remove-orphans
}

health() {
  local out
  out=$(dc exec -T rails wget -qO- http://127.0.0.1:3000/api 2>/dev/null) || return 1
  case $out in *'"version"'*) return 0 ;; *) return 1 ;; esac
}

running_ref() {
  local cid
  cid=$(dc ps -q "$1" 2>/dev/null | head -n 1)
  test -n "$cid" || return 0
  docker inspect --format '{{.Config.Image}}' "$cid" </dev/null 2>/dev/null || true
}

# --- Commands -----------------------------------------------------------------------------------------

ask() {
  local prompt=$1 answer=""
  test -r /dev/tty || die "$2 is required (no terminal to ask it on)"
  printf '%s' "$prompt" >/dev/tty
  IFS= read -r answer </dev/tty || true
  say "$answer"
}

cmd_install() {
  check_docker
  need openssl awk
  case $EDITION in free | pro) ;; *) die "--edition is free or pro" ;; esac
  test -n "$DOMAIN" || DOMAIN=$(ask "Domain of this Chatwoot (like chat.example.com): " --domain)
  check_domain "$DOMAIN"
  test -n "$EMAIL" || EMAIL=$(ask "Email for the HTTPS certificate (Let's Encrypt): " --email)
  check_email "$EMAIL"
  local image=$FREE_IMAGE
  test "$EDITION" = free || image=$PRO_IMAGE
  if test -z "$VERSION"; then
    step "finding the newest $EDITION release"
    VERSION=$(latest_of "$EDITION")
  fi
  check_tag "$VERSION" "$EDITION"

  step "checking that $DIR is a new installation"
  test ! -e "$DIR" || die "$DIR already exists. To update it, use \`chatwoot.sh update\`; to install beside it, pass another --dir"
  local project found
  project=$(basename "$DIR" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')
  test -n "$project" || die "cannot name a Compose project after $DIR"
  found=$(docker compose ls -a -q </dev/null) || die "docker compose ls failed"
  ! printf '%s\n' "$found" | grep -qx "$project" ||
    die "Docker already has a Compose project named $project: use \`chatwoot.sh update\`, or another --dir"
  found=$(docker volume ls -q </dev/null | grep -Ex "${project}_(storage|postgres|redis|caddy_data|caddy_config)" | tr '\n' ' ' || true)
  test -z "$found" || die "Docker has volumes of an earlier installation named $project (${found% }): nothing was changed"

  step "writing $DIR"
  local parent tmp k
  parent=$(dirname "$DIR")
  mkdir -p "$parent"
  tmp=$(mktemp -d "$parent/.chatwoot-install.XXXXXX")
  # shellcheck disable=SC2064 # NOTE: expanded now, since the local is gone when the trap runs.
  trap "rm -rf '$tmp'" EXIT
  write_compose "$tmp/compose.yaml"
  write_caddyfile "$tmp/Caddyfile"
  (umask 077 && : >"$tmp/.env")
  env_set COMPOSE_PROJECT_NAME "$project" "$tmp/.env"
  env_set CHATWOOT_IMAGE "$image" "$tmp/.env"
  env_set CHATWOOT_VERSION "$VERSION" "$tmp/.env"
  env_set DOMAIN "$DOMAIN" "$tmp/.env"
  if test "$TLS" = internal; then env_set CADDY_TLS internal "$tmp/.env"; else env_set CADDY_TLS "$EMAIL" "$tmp/.env"; fi
  env_set POSTGRES_PASSWORD "$(openssl rand -hex 24)" "$tmp/.env"
  env_set REDIS_PASSWORD "$(openssl rand -hex 24)" "$tmp/.env"
  env_set SECRET_KEY_BASE "$(openssl rand -hex 64)" "$tmp/.env"
  env_set COMPOSE_SUM "$(file_sum "$tmp/compose.yaml")" "$tmp/.env"
  # shellcheck disable=SC2163 # NOTE: unexports each name in the list.
  for k in CHATWOOT_IMAGE CHATWOOT_VERSION DOMAIN CADDY_TLS COMPOSE_PROJECT_NAME COMPOSE_FILE $SECRETS; do export -n "$k" 2>/dev/null || true; done
  # NOTE: the images come down before the folder gets its name, so a failed pull (a missing docker
  # login) leaves nothing behind and the same command can run again.
  if test -z "$NO_START"; then
    (cd "$tmp" && pull_images) || exit 1
  fi
  chmod 755 "$tmp"
  mv "$tmp" "$DIR"
  trap - EXIT
  say "$image:$VERSION for $DOMAIN, new secrets in $DIR/.env (mode 600)"

  if test -n "$NO_START"; then
    say "not started (--no-start): cd $DIR && docker compose up -d --wait"
    return 0
  fi
  cd "$DIR"
  step "starting (the first start prepares the database and takes a few minutes)"
  start || die "the services did not become healthy (cd $DIR && docker compose ps; docker compose logs rails)"
  health || die "Chatwoot did not answer /api (cd $DIR && docker compose logs rails)"
  step "installed"
  say "Open https://$DOMAIN/ to create the administrator account."
  test "$EDITION" = free || say "Then link it to your license: Super Admin > fazer.ai, as the license card on app.fazer.ai explains."
}

backup_dir() { say "${BACKUP_DIR:-$HOME/chatwoot-backups}"; }

# NOTE: one file with the database (pg_dump custom format) and the storage volume (uploads), taken
# with the app running: Chatwoot keeps writing, so the two are as consistent as a live copy gets.
do_backup() {
  local dir work final
  dir=$(backup_dir)
  (umask 077 && mkdir -p "$dir")
  chmod 700 "$dir"
  work=$(mktemp -d "$dir/.backup.XXXXXX")
  dc exec -T postgres pg_dump -Fc -U postgres chatwoot_production >"$work/database.dump" ||
    { rm -rf "$work"; die "pg_dump failed (is the postgres service running? docker compose ps)"; }
  test -s "$work/database.dump" || { rm -rf "$work"; die "pg_dump wrote nothing"; }
  dc run --rm --no-deps -T --entrypoint tar rails czf - -C /app/storage . >"$work/storage.tar.gz" ||
    { rm -rf "$work"; die "could not copy the storage volume"; }
  env_get CHATWOOT_VERSION >"$work/version"
  final="$dir/chatwoot-$(date +%Y-%m-%d-%H%M%S).tar"
  tar cf "$final" -C "$work" database.dump storage.tar.gz version
  chmod 600 "$final"
  rm -rf "$work"
  say "backup: $final"
  say "copy it, and a protected copy of $DIR/.env, off this server"
  LAST_BACKUP=$final
}

cmd_backup() {
  in_dir
  check_docker
  step "backing up the database and the uploads"
  do_backup
}

cmd_restore() {
  test -n "$FILE" && test -f "$FILE" || die "pass the backup file to restore (chatwoot.sh restore FILE)"
  case $FILE in /*) ;; *) FILE="$(pwd)/$FILE" ;; esac
  in_dir
  check_docker
  local work
  work=$(mktemp -d)
  # shellcheck disable=SC2064 # NOTE: expanded now, since the local is gone when the trap runs.
  trap "rm -rf '$work'" EXIT
  tar xf "$FILE" -C "$work" database.dump storage.tar.gz version 2>/dev/null ||
    die "$FILE is not a backup of this script"
  local from
  from=$(cat "$work/version")
  test "$from" = "$(env_get CHATWOOT_VERSION)" ||
    say "note: the backup is of $from and this installation runs $(env_get CHATWOOT_VERSION); the next start migrates it"
  if test -z "$YES"; then
    local answer
    answer=$(ask "This replaces the database and the uploads of $DIR with $FILE. Type restore to continue: " --yes)
    test "$answer" = restore || die "nothing was changed"
  fi
  step "stopping Chatwoot"
  dc stop rails sidekiq caddy
  dc up -d --wait postgres redis
  step "restoring the database"
  dc exec -T postgres dropdb -U postgres --if-exists --force chatwoot_production
  dc exec -T postgres createdb -U postgres -O postgres chatwoot_production
  docker compose exec -T postgres pg_restore -U postgres -d chatwoot_production --no-owner --no-acl <"$work/database.dump" ||
    die "pg_restore failed: the database is partly restored; run the restore again"
  step "restoring the uploads"
  docker compose run --rm --no-deps -T --entrypoint sh rails -c 'find /app/storage -mindepth 1 -delete && tar xzf - -C /app/storage' \
    <"$work/storage.tar.gz" || die "could not restore the storage volume"
  step "starting"
  start || die "the services did not become healthy after the restore (docker compose ps; docker compose logs rails)"
  health || die "Chatwoot did not answer /api after the restore (docker compose logs rails)"
  say "restored $FILE"
}

cmd_update() {
  in_dir
  check_docker
  local image current edition
  image=$(env_get CHATWOOT_IMAGE)
  current=$(env_get CHATWOOT_VERSION)
  edition=free
  test "$image" != "$PRO_IMAGE" || edition=pro
  if test -z "$VERSION"; then
    step "finding the newest $edition release"
    VERSION=$(latest_of "$edition")
  fi
  check_tag "$VERSION" "$edition"
  test "$(file_sum compose.yaml)" = "$(env_get COMPOSE_SUM)" ||
    die "compose.yaml was edited. Move the change to compose.override.yaml (a variable goes to .env), then run the update again"

  if test "$VERSION" = "$current"; then
    say "already on $current; checking that it runs"
    start || die "the services did not become healthy (docker compose ps; docker compose logs rails)"
    health || die "Chatwoot did not answer /api (docker compose logs rails)"
    say "running $image:$current"
    return 0
  fi
  if test "$(newest_tag "$(printf '%s\n%s' "$current" "$VERSION")")" = "$current"; then
    test -n "$YES" || die "$VERSION is older than $current: going back needs the backup taken before $current (chatwoot.sh restore), or --yes when you know its database has no migration of the newer version"
  fi

  step "pulling $image:$VERSION"
  ( export CHATWOOT_VERSION=$VERSION && pull_images ) || exit 1

  LAST_BACKUP=""
  if test -z "$NO_BACKUP"; then
    step "backing up before the update"
    do_backup
  fi

  step "updating $current to $VERSION (migrations run on the way up)"
  write_compose compose.yaml
  env_set COMPOSE_SUM "$(file_sum compose.yaml)"
  env_set CHATWOOT_VERSION "$VERSION"
  if start && health; then
    say "updated from $current to $VERSION"
    return 0
  fi
  step "$VERSION did not come up: going back to $current"
  env_set CHATWOOT_VERSION "$current"
  if start && health; then
    say "back on $current, which answers. Logs of the failed start: docker compose logs rails"
    test -z "$LAST_BACKUP" || say "if $VERSION ran migrations before failing and $current misbehaves, restore $LAST_BACKUP"
    exit 1
  fi
  die "neither $VERSION nor $current came up. Restore ${LAST_BACKUP:-the last backup} with chatwoot.sh restore"
}

# --- Arguments ----------------------------------------------------------------------------------------

main() {
  CMD=${1:-}
  test -n "$CMD" || usage 1
  shift
  EDITION="" VERSION="" DOMAIN="" EMAIL="" TLS="" NO_START="" NO_BACKUP="" FILE="" YES="" BACKUP_DIR="${BACKUP_DIR:-}"
  DIR="$HOME/chatwoot"
  while test $# -gt 0; do
    case $1 in
      --edition) EDITION=${2:-}; shift 2 ;;
      --version) VERSION=${2:-}; shift 2 ;;
      --domain) DOMAIN=${2:-}; shift 2 ;;
      --email) EMAIL=${2:-}; shift 2 ;;
      --tls) TLS=${2:-}; test "$TLS" = internal || die "--tls takes only internal"; shift 2 ;;
      --dir) DIR=${2:-}; shift 2 ;;
      --backup-dir) BACKUP_DIR=${2:-}; shift 2 ;;
      --no-start) NO_START=1; shift ;;
      --no-backup) NO_BACKUP=1; shift ;;
      --yes) YES=1; shift ;;
      -h | --help) usage 0 ;;
      -*) die "unknown option $1 (chatwoot.sh --help)" ;;
      *) test -z "$FILE" || die "unexpected argument $1"; FILE=$1; shift ;;
    esac
  done
  case $DIR in /*) ;; *) DIR="$(pwd)/$DIR" ;; esac
  DIR=${DIR%/}
  # NOTE: the edition follows the version when only the version is given (a -pro tag is Pro).
  if test -n "$VERSION" && test -n "$(edition_of_tag "$VERSION")"; then
    if test -z "$EDITION"; then
      EDITION=$(edition_of_tag "$VERSION")
    elif test "$CMD" = install && test "$(edition_of_tag "$VERSION")" != "$EDITION"; then
      die "$VERSION is a $(edition_of_tag "$VERSION") version and --edition is $EDITION"
    fi
  fi
  test -n "$EDITION" || EDITION=free
  case $CMD in
    install) unset COMPOSE_PROJECT_NAME COMPOSE_FILE; cmd_install ;;
    update) cmd_update ;;
    backup) cmd_backup ;;
    restore) cmd_restore ;;
    version) say "chatwoot.sh $SCRIPT_VERSION" ;;
    -h | --help | help) usage 0 ;;
    *) die "unknown command $CMD (chatwoot.sh --help)" ;;
  esac
}

# NOTE: sourced by the tests (CHATWOOT_SH_LIB=1) to call the functions without running a command.
test -n "${CHATWOOT_SH_LIB:-}" || main "$@"
