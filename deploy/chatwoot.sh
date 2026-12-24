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
# NOTE: the first releases that keep the WhatsApp pairings in a schema of the Chatwoot database. An
# older one keeps them in a database of its own, which a backup would miss, and the oldest have no
# docker/entrypoints/sidekiq.sh, which compose.yaml runs.
FREE_FLOOR="v4.20.0-fazer-ai.150"
PRO_FLOOR="v4.20.0-fazer-ai-pro.171"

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
  local tag=$1 edition=$2 floor=$FREE_FLOOR
  test "$edition" != pro || floor=$PRO_FLOOR
  case $edition in
    free) printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+-fazer-ai\.[0-9]+(\.[0-9]+)?$' ||
      die "a Free version looks like v4.20.3-fazer-ai.162, not \"$tag\"" ;;
    pro) printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+-fazer-ai-pro\.[0-9]+(\.[0-9]+)?$' ||
      die "a Pro version looks like v4.20.3-fazer-ai-pro.182, not \"$tag\"" ;;
    *) die "unknown edition $edition" ;;
  esac
  test "$(newest_tag "$(printf '%s\n%s' "$floor" "$tag")")" = "$tag" ||
    die "$tag is older than $floor, the first version this script supports: nothing was changed"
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
  restart: unless-stopped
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
  # NOTE: every other Chatwoot variable (MAILER_SENDER_EMAIL, RESEND_API_KEY, SMTP_*, ...) goes in
  # .env and reaches both services through env_file, only when it is set, so Chatwoot's own
  # defaults hold for the rest.
  env_file:
    - .env

services:
  rails:
    <<: *chatwoot
    entrypoint: docker/entrypoints/rails.sh
    command: ["bundle", "exec", "rails", "s", "-p", "3000", "-b", "0.0.0.0"]
    healthcheck:
      # NOTE: the proto header keeps FORCE_SSL from redirecting a probe that never passes Caddy.
      test: ["CMD-SHELL", "wget -qO- --header='X-Forwarded-Proto: https' http://127.0.0.1:3000/api | grep '\"queue_services\":\"ok\"' | grep -q '\"data_services\":\"ok\"'"]
      interval: 15s
      timeout: 10s
      retries: 10
      start_period: 600s

  sidekiq:
    <<: *chatwoot
    entrypoint: docker/entrypoints/sidekiq.sh
    # NOTE: longer than the :timeout: of config/sidekiq.yml (25s), so a running job finishes or goes
    # back to the queue before Docker kills the worker, with time for the embedded connector to
    # hand its WhatsApp sessions back.
    stop_grace_period: 60s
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
    restart: unless-stopped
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
    restart: unless-stopped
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
    restart: unless-stopped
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
  # NOTE: one backup, update or restore at a time: a backup from cron would start the Redis that a
  # running restore stopped. The lock is on the folder itself, and the kernel drops it when the script
  # and the docker commands it started are gone, killed or not.
  if command -v flock >/dev/null 2>&1; then
    exec 9<.
    flock -n 9 || die "another chatwoot.sh is running on $DIR: wait for it to finish. Nothing was changed"
  fi
  # NOTE: a variable exported in the shell wins over .env in every docker compose call.
  local k
  for k in CHATWOOT_IMAGE CHATWOOT_VERSION DOMAIN COMPOSE_PROJECT_NAME COMPOSE_FILE $SECRETS; do
    if printenv "$k" >/dev/null && test "$(printenv "$k")" != "$(env_get "$k")"; then
      die "$k is exported in this shell with a value other than the one in $DIR/.env: unset it (unset $k) and run again"
    fi
    # NOTE: equal to .env, so dropping it loses nothing, and a later env_set of .env is what counts.
    unset "$k"
  done
}

# NOTE: the value of KEY in the environment of SERVICE, from the output of `docker compose config` on
# stdin (services at two spaces, their environment at six). Empty when it is unset, null or "".
resolved_env() {
  awk -v svc="  $1:" -v key="      $2: " '
    /^[^ ]/ { top = $0 }
    /^  [^ ]/ { service = $0 }
    /^    [^ ]/ { section = $0 }
    top == "services:" && service == svc && section == "    environment:" && index($0, key) == 1 && !found {
      found = 1
      v = substr($0, length(key) + 1)
      if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
      else if (v == "null") v = ""
      print v
    }'
}

# NOTE: refuses a Chatwoot whose database or Redis is not the one of this stack: backup, restore and
# update only reach the postgres and redis services here, so they would copy the wrong data and call
# it done. It reads the resolved configuration, since the setting can come from .env or from
# compose.override.yaml, for one service or both. The value is never printed, since it may hold a
# password.
check_stores() {
  local config svc key value ok
  config=$(dc config) || die "docker compose config failed in $DIR"
  for svc in rails sidekiq; do
    for key in DATABASE_URL POSTGRES_HOST POSTGRES_PORT POSTGRES_DATABASE REDIS_URL REDIS_SENTINELS WAC_DATABASE_URL; do
      value=$(printf '%s\n' "$config" | resolved_env "$svc" "$key")
      ok=""
      case $key in
        DATABASE_URL | REDIS_SENTINELS) test -n "$value" || ok=1 ;;
        POSTGRES_HOST) test "$value" != postgres || ok=1 ;;
        POSTGRES_PORT) test "$value" != 5432 || ok=1 ;;
        POSTGRES_DATABASE) test "$value" != chatwoot_production || ok=1 ;;
        REDIS_URL) ! printf '%s' "$value" | grep -Eq '^redis://([^@/]*@)?redis(:6379)?(/[0-9]*)?$' || ok=1 ;;
        WAC_DATABASE_URL)
          if test -z "$value"; then
            ok=1
          elif printf '%s' "$value" | grep -Eq '^postgres(ql)?://([^@/]*@)?postgres(:5432)?/chatwoot_production(\?.*)?$' &&
            ! printf '%s' "$value" | grep -Eq '[?&](host|port|dbname)='; then
            ok=1
          fi
          ;;
      esac
      test -n "$ok" ||
        die "$key of the $svc service points outside this installation (.env or compose.override.yaml): this script manages only its own postgres and redis, so backup, restore and update would miss the data Chatwoot uses. Nothing was changed"
    done
  done
}

# NOTE: fails unless the running rails and sidekiq are IMAGE:VERSION.
check_running() {
  local want=$1 svc ref
  for svc in rails sidekiq; do
    ref=$(running_ref "$svc")
    test "$ref" = "$want" || { say "$svc runs ${ref:-nothing}, not $want" >&2; return 1; }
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
    *) die "could not pull$failed (a release published minutes ago may still be building its image: try again later, or pass --version with the previous one)" ;;
  esac
}

# NOTE: the first start runs every migration of an empty database, which takes minutes on a small
# server; the rails healthcheck allows ten.
start() {
  dc up -d --wait --wait-timeout "${CHATWOOT_SH_WAIT:-900}" --remove-orphans
}

health() {
  local out
  out=$(dc exec -T rails wget -qO- --header='X-Forwarded-Proto: https' http://127.0.0.1:3000/api 2>/dev/null) || return 1
  case $out in *'"queue_services":"ok"'*) ;; *) return 1 ;; esac
  case $out in *'"data_services":"ok"'*) return 0 ;; *) return 1 ;; esac
}

# NOTE: brings SERVICE up and waits for its healthcheck, without touching the others.
up_one() {
  dc up -d --wait --wait-timeout "${CHATWOOT_SH_WAIT:-900}" "$1"
}

# NOTE: brings IMAGE:VERSION up in the only safe order, and leaves in REACHED how far it got: rails,
# pending (Rails runs, a migration does not), worker (Sidekiq was told to start), caddy, running.
# rails.sh starts the server even when a migration failed, so the schema is checked before the worker,
# the first thing that acts outside (messages, webhooks), and Caddy comes last, so no request reaches
# a version that did not pass.
bring_up() {
  local ref=$1 out
  REACHED=rails
  up_one rails && health && test "$(running_ref rails)" = "$ref" || return 1
  REACHED=pending
  out=$(dc exec -T rails bundle exec rails db:abort_if_pending_migrations 2>&1) || {
    printf '%s\n' "$out" | tail -n 20 >&2
    return 1
  }
  REACHED=worker
  up_one sidekiq && check_running "$ref" && health || return 1
  REACHED=caddy
  start || return 1
  REACHED=running
}

# NOTE: the image SERVICE runs. A one-off container (docker compose run) of the service does not count.
running_ref() {
  local cid
  cid=$(docker ps -q --filter "label=com.docker.compose.project=$(env_get COMPOSE_PROJECT_NAME)" \
    --filter "label=com.docker.compose.service=$1" --filter label=com.docker.compose.oneoff=False 2>/dev/null </dev/null | head -n 1)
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

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

BACKUP_FILES="database.dump storage.tar.gz redis.rdb version"

# NOTE: one file with the database (pg_dump custom format), the storage volume (uploads), a snapshot
# of Redis (Sidekiq's queues), the version it ran and the checksums of all four. `chatwoot.sh
# backup` takes it with the app running, so a write in the middle can land in one part and not the
# others; the update stops Rails and Sidekiq first, which makes its backup an exact recovery point.
# NOTE: every step checks its own status: the update calls this inside $(...), where errexit is off.
do_backup() {
  local dir work final
  dir=$(backup_dir)
  if test ! -d "$dir"; then
    (umask 077 && mkdir -p "$dir") || die "cannot create $dir"
  fi
  dc up -d --wait --no-recreate postgres redis || die "the postgres and redis services did not start (docker compose ps)"
  work=$(mktemp -d "$dir/.backup.XXXXXX") || die "cannot write in $dir"
  dc exec -T postgres pg_dump -Fc -U postgres chatwoot_production >"$work/database.dump" &&
    test -s "$work/database.dump" ||
    { rm -rf "$work"; die "could not dump the database into $dir (is the postgres service running, is the disk full?)"; }
  dc run --rm --no-deps -T --entrypoint tar rails czf - -C /app/storage --exclude ./.restore-new --exclude ./.restore-old . >"$work/storage.tar.gz" ||
    { rm -rf "$work"; die "could not copy the storage volume"; }
  # NOTE: SAVE answers ERR while a background save runs, with exit status 0, so the answer itself is
  # checked, and retried for a while.
  dc exec -T redis sh -c 'for i in $(seq 60); do
      r=$(redis-cli -a "$REDIS_PASSWORD" --no-auth-warning SAVE)
      if test "$r" = OK; then cat /data/dump.rdb; exit 0; fi
      sleep 1
    done
    echo "redis SAVE: $r" >&2; exit 1' >"$work/redis.rdb" &&
    test -s "$work/redis.rdb" ||
    { rm -rf "$work"; die "could not copy Redis (is the redis service running? docker compose ps)"; }
  env_get CHATWOOT_VERSION >"$work/version" && test -s "$work/version" ||
    { rm -rf "$work"; die "could not record the version"; }
  # shellcheck disable=SC2086 # NOTE: BACKUP_FILES is a list of plain names.
  (cd "$work" && sha256 $BACKUP_FILES >SHA256SUMS) || { rm -rf "$work"; die "could not checksum the backup"; }
  final="$dir/chatwoot-$(date +%Y-%m-%d-%H%M%S).tar"
  # shellcheck disable=SC2086
  (umask 077 && tar cf "$work/backup.tar" -C "$work" $BACKUP_FILES SHA256SUMS) &&
    tar tf "$work/backup.tar" >/dev/null && mv "$work/backup.tar" "$final" ||
    { rm -rf "$work"; die "could not write $final (is the disk full?)"; }
  rm -rf "$work"
  say "backup: $final"
  say "copy it, and a protected copy of $DIR/.env, off this server"
  LAST_BACKUP=$final
}

cmd_backup() {
  in_dir
  check_docker
  check_stores
  check_no_unfinished_restore
  step "backing up the database, the uploads and the queues"
  do_backup
}

# NOTE: unpacks FILE into WORK and checks it whole (checksums, gzip, the dump's table of contents)
# before anything of the installation is touched. The dump is read by a throwaway container, so the
# check works with the installation stopped.
open_backup() {
  local file=$1 work=$2
  # shellcheck disable=SC2086
  tar xf "$file" -C "$work" $BACKUP_FILES SHA256SUMS 2>/dev/null || die "$file is not a backup of this script"
  (cd "$work" && sha256 -c SHA256SUMS >/dev/null 2>&1) || die "$file is damaged (checksums do not match): nothing was changed"
  check_tag "$(cat "$work/version")" "$(edition_of_tag "$(env_get CHATWOOT_VERSION)")"
  gzip -t "$work/storage.tar.gz" 2>/dev/null || die "the uploads in $file are damaged: nothing was changed"
  # NOTE: docker compose directly, since dc() feeds stdin from /dev/null.
  docker compose run --rm --no-deps -T --entrypoint pg_restore postgres -l >/dev/null 2>&1 <"$work/database.dump" ||
    die "the database in $file is damaged: nothing was changed"
}

# NOTE: removes the one-off containers of an earlier run. Killing the script does not stop the one it was
# waiting for, which would go on writing to the volumes under this restore.
remove_leftover_runs() {
  local ids
  ids=$(docker ps -aq --filter "label=com.docker.compose.project=$(env_get COMPOSE_PROJECT_NAME)" \
    --filter label=com.docker.compose.oneoff=True </dev/null) || return 1
  # shellcheck disable=SC2086 # NOTE: a list of ids.
  test -z "$ids" || docker rm -f $ids >/dev/null </dev/null
}

# NOTE: drops the database if it is there, ending any session on it.
drop_db() {
  dc exec -T -e PGOPTIONS='-c client_min_messages=warning' postgres dropdb -U postgres --if-exists --force "$1"
}

# NOTE: chatwoot_restore becomes chatwoot_production, and the live database becomes chatwoot_old with
# FILE in its comment, in one transaction, so there is never a moment without the one or the other.
# On a retry chatwoot_old already holds the data of before the first attempt, and stays. With no live
# database, chatwoot_old is an empty one, since it is also the mark of an unfinished restore. A database
# with an open session cannot be renamed, so the sessions are ended first, again when a client
# reconnected in between.
switch_databases() {
  local file=$1 names aside="" try
  names=$(dc exec -T postgres psql -U postgres -d postgres -Atc 'SELECT datname FROM pg_database') || return 1
  if printf '%s\n' "$names" | grep -qx chatwoot_production; then
    if printf '%s\n' "$names" | grep -qx chatwoot_old; then
      aside="ALTER DATABASE chatwoot_production RENAME TO chatwoot_discarded;"
    else
      aside="ALTER DATABASE chatwoot_production RENAME TO chatwoot_old;"
    fi
  elif ! printf '%s\n' "$names" | grep -qx chatwoot_old; then
    dc exec -T postgres createdb -U postgres -T template0 -O postgres chatwoot_old || return 1
  fi
  for try in 1 2 3 4 5; do
    test "$try" = 1 || sleep 1
    docker compose exec -T postgres psql -U postgres -d postgres -q -v ON_ERROR_STOP=1 -v file="$file" >/dev/null <<SQL && return 0
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('chatwoot_production', 'chatwoot_restore');
BEGIN;
$aside
ALTER DATABASE chatwoot_restore RENAME TO chatwoot_production;
COMMENT ON DATABASE chatwoot_old IS :'file';
COMMIT;
SQL
  done
  return 1
}

# NOTE: runs in a container with the storage volume. Everything live goes to .restore-old, then
# everything of .restore-new goes live. An entry already in .restore-old was moved by an attempt that
# stopped halfway, so the live one of the same name came out of a backup. Nothing of before is deleted
# here, and rmdir fails if anything of the backup was left behind.
SWITCH_UPLOADS='
  set -e
  cd /app/storage
  mkdir -p .restore-old
  for entry in * .[!.]* ..?*; do
    test -e "$entry" || test -L "$entry" || continue
    case $entry in .restore-new | .restore-old) continue ;; esac
    if test -e ".restore-old/$entry" || test -L ".restore-old/$entry"; then
      rm -rf "./$entry"
    else
      mv "./$entry" .restore-old/
    fi
  done
  cd .restore-new
  for entry in * .[!.]* ..?*; do
    test -e "$entry" || test -L "$entry" || continue
    mv "./$entry" ../
  done
  cd ..
  rmdir .restore-new'

# NOTE: puts the backup FILE, unpacked in WORK, in place and starts the version it was taken from. The
# database goes to a new name and the uploads to a new folder first, and only when both are whole do
# they replace the live ones, so a failure before that leaves the installation as it was. From the
# switch on, what was live is kept (chatwoot_old, .restore-old) until everything is in place, and
# running the same restore again finishes one that stopped at any point. Redis goes back to the
# snapshot of the same moment: its queues and caches must match the database, so a job queued later
# (deleting an inbox, say) does not act on the restored data, and a job queued before (a reply waiting
# to be sent) is not lost.
restore_from() {
  local work=$1 file=$2 from unfinished state retry
  from=$(cat "$work/version")
  ( CHATWOOT_VERSION=$from && export CHATWOOT_VERSION && pull_images ) || exit 1
  # NOTE: Redis stays stopped until its snapshot is in place: a damaged dump.rdb of its own must not
  # keep the restore from replacing it, and a Redis that shuts down writes its state over the file.
  dc stop caddy rails sidekiq redis
  remove_leftover_runs || die "could not remove the containers of an earlier run (docker ps -a): nothing was changed"
  dc up -d --wait postgres
  retry="Chatwoot stays stopped, and the data of before the restore is kept (the chatwoot_old database, and .restore-old in the storage volume). Fix the cause and run \`chatwoot.sh restore $file\` again"
  unfinished=$(unfinished_restore) || exit 1
  if test -n "$unfinished"; then
    say "the restore of $unfinished stopped halfway: this one replaces it"
    state=$retry
  else
    state="the installation was not changed (\`chatwoot.sh update --version $(env_get CHATWOOT_VERSION)\` starts it again)"
  fi
  step "restoring the database"
  drop_db chatwoot_discarded &&
    drop_db chatwoot_restore &&
    dc exec -T postgres createdb -U postgres -T template0 -O postgres chatwoot_restore ||
    die "could not create a database to restore into: $state"
  if ! docker compose exec -T postgres pg_restore -U postgres -d chatwoot_restore --no-owner --no-acl --exit-on-error <"$work/database.dump"; then
    drop_db chatwoot_restore || true
    die "pg_restore failed: $state"
  fi
  step "restoring the uploads"
  # shellcheck disable=SC2016 # NOTE: $1 is the container's.
  if ! docker compose run --rm --no-deps -T --entrypoint sh rails -c \
    'test -n "$1" || rm -rf /app/storage/.restore-old
     rm -rf /app/storage/.restore-new && mkdir /app/storage/.restore-new && tar xzf - -C /app/storage/.restore-new' \
    sh "$unfinished" <"$work/storage.tar.gz"; then
    drop_db chatwoot_restore || true
    die "could not unpack the uploads: $state"
  fi
  step "switching to the restored data"
  if ! switch_databases "$file"; then
    # NOTE: an answer lost after the commit looks like a failure too, so the databases tell.
    test -z "$(unfinished_restore)" || state=$retry
    die "could not switch the database: $state"
  fi
  dc run --rm --no-deps -T --entrypoint sh rails -c "$SWITCH_UPLOADS" || die "could not switch the uploads. $retry"
  # NOTE: the size is checked because a script killed here closes stdin, which cat takes for the end.
  # shellcheck disable=SC2016
  docker compose run --rm --no-deps -T --entrypoint sh redis -c \
    'cat >/data/dump.rdb.new && test "$(wc -c </data/dump.rdb.new)" -eq "$1" && mv /data/dump.rdb.new /data/dump.rdb' \
    sh "$(($(wc -c <"$work/redis.rdb")))" <"$work/redis.rdb" || die "could not restore Redis. $retry"
  env_set CHATWOOT_VERSION "$from"
  # NOTE: chatwoot_old goes last, since it is the mark of an unfinished restore.
  dc run --rm --no-deps -T --entrypoint sh rails -c 'rm -rf /app/storage/.restore-old' &&
    drop_db chatwoot_discarded &&
    drop_db chatwoot_old ||
    die "the data is restored, but the copy of before could not be deleted. $retry"
  step "starting $from"
  bring_up "$(env_get CHATWOOT_IMAGE):$from" ||
    die "the data is restored, but $from did not become healthy (docker compose ps; docker compose logs rails sidekiq). \`chatwoot.sh update --version $from\` tries to start it again"
}

cmd_restore() {
  test -n "$FILE" && test -f "$FILE" || die "pass the backup file to restore (chatwoot.sh restore FILE)"
  case $FILE in /*) ;; *) FILE="$(pwd)/$FILE" ;; esac
  in_dir
  check_docker
  check_stores
  local work
  work=$(mktemp -d)
  # shellcheck disable=SC2064 # NOTE: expanded now, since the local is gone when the trap runs.
  trap "rm -rf '$work'" EXIT
  open_backup "$FILE" "$work"
  local from
  from=$(cat "$work/version")
  test "$from" = "$(env_get CHATWOOT_VERSION)" ||
    say "the backup is of $from and this installation runs $(env_get CHATWOOT_VERSION): the restore brings it back to $from, the version that wrote that database"
  if test -z "$YES"; then
    local answer
    answer=$(ask "This replaces the database, the uploads and the queues of $DIR with $FILE. Type restore to continue: " --yes)
    test "$answer" = restore || die "nothing was changed"
  fi
  step "stopping Chatwoot"
  restore_from "$work" "$FILE"
  say "restored $FILE"
}

# NOTE: the backup file of a restore that stopped halfway through its switch; empty when there is none.
# The mark is the chatwoot_old database, which exists only from the switch of the databases until
# everything else is in place, with the file in its comment.
unfinished_restore() {
  dc up -d --wait --no-recreate postgres >&2 || die "the postgres service did not start (docker compose logs postgres)"
  dc exec -T postgres psql -U postgres -d postgres -Atc \
    "SELECT coalesce(shobj_description(oid, 'pg_database'), 'a backup') FROM pg_database WHERE datname = 'chatwoot_old'" ||
    die "could not list the databases (docker compose logs postgres)"
}

check_no_unfinished_restore() {
  local file
  file=$(unfinished_restore) || exit 1
  test -z "$file" ||
    die "the restore of $file stopped halfway, so the database, the uploads and the queues may not match: run \`chatwoot.sh restore $file\` again first. Nothing was changed"
}

schema_state() {
  dc exec -T postgres psql -U postgres -d chatwoot_production -Atc \
    'SELECT count(*) || max(version) FROM schema_migrations' 2>/dev/null
}

# NOTE: the update stopped Chatwoot to back it up; this starts the same version again and says
# whether it answers.
back_up_failed() {
  if bring_up "$(env_get CHATWOOT_IMAGE):$(env_get CHATWOOT_VERSION)"; then
    die "$1, so nothing was updated; $(env_get CHATWOOT_VERSION) is running again"
  fi
  die "$1, so nothing was updated, and $(env_get CHATWOOT_VERSION) did not come back (docker compose ps; docker compose logs rails)"
}

# NOTE: the update to the version already in .env, which is also how an update that failed or was
# interrupted is run again. A Rails left running by it already tried its migrations, which only a new
# start tries again. What did not serve before this command is stopped again when it fails.
ensure_running() {
  local ref=$1 serving rails_was state="" backup
  serving=$(dc ps -q --status running caddy)
  rails_was=$(dc ps -q --status running rails)
  bring_up "$ref" || true
  if test "$REACHED" = pending && test -n "$rails_was"; then
    say "restarting Rails to run the pending migrations"
    dc stop caddy rails sidekiq
    bring_up "$ref" || true
  fi
  test "$REACHED" != running || return 0
  if test "$REACHED" = pending || test -z "$serving"; then
    dc stop caddy rails sidekiq
    state=" Chatwoot stays stopped."
  fi
  backup=$(find "$(backup_dir)" -maxdepth 1 -name 'chatwoot-*.tar' 2>/dev/null | sort | tail -n 1) || backup=""
  case $REACHED in
    pending) die "$ref has a migration that does not run (above; docker compose logs rails).$state Fix the cause and run this update again, or go back with \`chatwoot.sh restore\` and the backup taken before the update (the newest is ${backup:-not in $(backup_dir)})" ;;
    caddy) die "$ref runs, but Caddy did not start, so Chatwoot is not reachable (docker compose logs caddy; is another service on port 80 or 443?).$state" ;;
    *) die "$ref did not become healthy (docker compose ps; docker compose logs rails sidekiq).$state" ;;
  esac
}

cmd_update() {
  in_dir
  check_docker
  check_stores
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
  # NOTE: an update that stopped between writing compose.yaml and recording its sum left the file this
  # script writes.
  local sum
  sum=$(file_sum compose.yaml)
  test "$sum" = "$(env_get COMPOSE_SUM)" || test "$sum" = "$(write_compose /dev/stdout | file_sum /dev/stdin)" ||
    die "compose.yaml was edited. Move the change to compose.override.yaml (a variable goes to .env), then run the update again"
  check_no_unfinished_restore

  if test "$VERSION" = "$current"; then
    say "already on $current; checking that it runs"
    ensure_running "$image:$current"
    say "running $image:$current"
    return 0
  fi
  if test "$(newest_tag "$(printf '%s\n%s' "$current" "$VERSION")")" = "$current"; then
    test -n "$YES" || die "$VERSION is older than $current: going back needs the backup taken before $current (chatwoot.sh restore), or --yes when you know its database has no migration of the newer version"
  fi

  step "pulling $image:$VERSION"
  ( CHATWOOT_VERSION=$VERSION && export CHATWOOT_VERSION && pull_images ) || exit 1

  # NOTE: Caddy stops with them and comes back only when the new version passed every check, so no
  # request reaches a version that may still be rolled back.
  step "stopping Chatwoot (offline until $VERSION answers)"
  dc stop caddy rails sidekiq
  LAST_BACKUP=""
  if test -z "$NO_BACKUP"; then
    step "backing up before the update"
    local out
    out=$(do_backup) || back_up_failed "the backup failed"
    printf '%s\n' "$out"
    LAST_BACKUP=$(printf '%s\n' "$out" | sed -n 's/^backup: //p')
    test -n "$LAST_BACKUP" && test -s "$LAST_BACKUP" || back_up_failed "the backup left no file"
  fi
  local before
  before=$(schema_state) || before=""

  step "updating $current to $VERSION (migrations run on the way up)"
  write_compose compose.yaml.new && mv compose.yaml.new compose.yaml
  env_set COMPOSE_SUM "$(file_sum compose.yaml)"
  env_set CHATWOOT_VERSION "$VERSION"
  if bring_up "$image:$VERSION"; then
    say "updated from $current to $VERSION"
    return 0
  fi
  test "$REACHED" != caddy ||
    die "$VERSION runs, but Caddy did not start, so Chatwoot is not reachable (docker compose logs caddy; is another service on port 80 or 443?)"

  step "$VERSION did not come up"
  dc stop caddy rails sidekiq
  # NOTE: once the new worker ran, it may have sent messages or called webhooks that a restore would
  # replay from the restored queues, and gone through jobs the old version would run again, with or
  # without a migration, so that choice is left to a person.
  test "$REACHED" != worker ||
    die "the worker of $VERSION started before the update failed: Chatwoot stays stopped. Read docker compose logs sidekiq, then either fix the cause and run the update to $VERSION again, or restore ${LAST_BACKUP:-your last backup} with chatwoot.sh restore (jobs the new worker already ran would run again)"
  # NOTE: a backup taken with everything stopped is the only exact way back while the new worker has
  # not run: a failed migration can leave tables or indexes behind without recording its version,
  # so an unchanged schema_migrations does not prove the database is untouched.
  if test -n "$LAST_BACKUP"; then
    say "restoring $LAST_BACKUP, taken with Chatwoot stopped, to go back to $current"
    local work
    work=$(mktemp -d)
    # shellcheck disable=SC2064 # NOTE: expanded now, since the local is gone when the trap runs.
    trap "rm -rf '$work'" EXIT
    open_backup "$LAST_BACKUP" "$work"
    restore_from "$work" "$LAST_BACKUP"
    say "back on $current with the data of the moment the update started. Logs of the failed start: docker compose logs rails"
    exit 1
  fi
  if test -n "$before" && test "$(schema_state)" = "$before"; then
    say "no migration was recorded: going back to $current"
    say "warning: without a backup this cannot prove a failed migration left nothing behind; watch docker compose logs rails"
    env_set CHATWOOT_VERSION "$current"
    bring_up "$image:$current" ||
      die "neither $VERSION nor $current came up (docker compose logs rails)"
    say "back on $current. Logs of the failed start: docker compose logs rails sidekiq"
    exit 1
  fi
  die "$VERSION migrated the database and failed, and there is no backup of before (--no-backup): Chatwoot stays stopped. Restore your last backup with chatwoot.sh restore, or fix the cause and run the update to $VERSION again"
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
