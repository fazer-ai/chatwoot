#!/usr/bin/env bash
# A docker that keeps one installation in the folder $STUB, for chatwoot_sh_test.sh. Databases are files
# in db/ (the content is the data), the storage volume is storage/, Redis is redis.rdb, and a running
# service is a file in running/ holding its image. Every call that matters goes to the log, one line each.
#
# STUB_FAIL: the calls whose log line matches this pattern fail. STUB_KILL: the script is killed (-9)
# right after the first call whose log line matches, and STUB_KILL_AT, right after that many lines, as
# when the server goes down there.
# broken/<name> (migration, worker) breaks that part of any version newer than v4.20.3-fazer-ai.162.
set -uo pipefail
STATE=$STUB

log() {
  printf '%s\n' "$1" >>"$STATE/log"
  if test -n "${STUB_FAIL:-}" && printf '%s' "$1" | grep -Eq "$STUB_FAIL"; then exit 1; fi
}
# NOTE: called once the effect of the call is in place.
after() {
  if test -n "${STUB_KILL:-}" && tail -n 1 "$STATE/log" | grep -Eq "$STUB_KILL" ||
    test "$(wc -l <"$STATE/log")" -eq "${STUB_KILL_AT:-0}"; then
    kill -9 "$(cat "$STATE/pid")"
    exit 1
  fi
}
finish() {
  after
  exit 0
}
env_of() { sed -n "s/^$1=//p" .env | tail -n 1; }
version() { printf '%s' "${CHATWOOT_VERSION:-$(env_of CHATWOOT_VERSION)}"; }
new_version() { case $(version) in *.162) return 1 ;; esac; }
running() { test -e "$STATE/running/$1"; }

up() {
  local svc=$1
  if running "$svc"; then
    case $svc in postgres | redis) return 0 ;; esac
    test "$(cat "$STATE/running/$svc")" != "$(version)" || return 0
  fi
  log "start $svc $(version)"
  version >"$STATE/running/$svc"
  case $svc in
    rails)
      # NOTE: like rails.sh, which creates a missing database, migrates, and serves even when a
      # migration failed.
      test -e "$STATE/db/chatwoot_production" || echo empty >"$STATE/db/chatwoot_production"
      if new_version && test -e "$STATE/migrates"; then
        grep -q first "$STATE/db/chatwoot_production" || echo "migration first" >>"$STATE/db/chatwoot_production"
        test -e "$STATE/broken/migration" || echo "migration second" >>"$STATE/db/chatwoot_production"
      fi
      ;;
    sidekiq) if new_version && test -e "$STATE/broken/worker"; then return 1; fi ;;
  esac
  after
}

# NOTE: the statements the script sends, on the database files. Statements between BEGIN and COMMIT
# apply together, and a rename is refused while a session is open (the file sessions).
sql() {
  local file=$1 line from to next="$STATE/db.next"
  while IFS= read -r line; do
    case $line in
      "SELECT pg_terminate_backend"*) rm -f "$STATE/sessions" ;;
      BEGIN*) rm -rf "$next" && cp -R "$STATE/db" "$next" ;;
      "ALTER DATABASE "*)
        test ! -e "$STATE/sessions" || return 1
        from=$(printf '%s' "$line" | awk '{ print $3 }')
        to=$(printf '%s' "$line" | awk '{ print $6 }' | tr -d ';')
        test -d "$next" && test -e "$next/$from" && test ! -e "$next/$to" || return 1
        mv "$next/$from" "$next/$to"
        ;;
      "COMMENT ON DATABASE chatwoot_old"*) printf '%s\n' "$file" >"$STATE/comment" ;;
      COMMIT*) rm -rf "$STATE/db" && mv "$next" "$STATE/db" ;;
    esac
  done
}

exec_postgres() {
  local all=$* last="" file="" name
  for last in "$@"; do case $last in file=*) file=${last#file=} ;; esac; done
  case $1 in
    pg_dump) log "pg_dump"; cat "$STATE/db/chatwoot_production" || exit 1; finish ;;
    pg_restore) log "pg_restore"; cat >"$STATE/db/chatwoot_restore"; finish ;;
    dropdb)
      log "dropdb $last"
      test -e "$STATE/db/$last" || case $all in *--if-exists*) ;; *) exit 1 ;; esac
      rm -f "$STATE/db/$last"
      finish
      ;;
    createdb) log "createdb $last"; test ! -e "$STATE/db/$last" || exit 1; : >"$STATE/db/$last"; finish ;;
    psql)
      case $all in
        *shobj_description*) test ! -e "$STATE/db/chatwoot_old" || cat "$STATE/comment" 2>/dev/null || echo "a backup" ;;
        *"SELECT datname FROM pg_database"*) for name in "$STATE"/db/*; do basename "$name"; done ;;
        *schema_migrations*) grep -c migration "$STATE/db/chatwoot_production" || true ;;
        *) log "switch databases"; sql "$file" || exit 1; finish ;;
      esac
      ;;
  esac
  exit 0
}

compose_run() {
  local entrypoint="" svc="" name
  while test $# -gt 0; do
    case $1 in
      --entrypoint) entrypoint=$2; shift 2 ;;
      -*) shift ;;
      *) svc=$1; shift; break ;;
    esac
  done
  case $svc.$entrypoint in
    postgres.pg_restore) cat >/dev/null; exit 0 ;;
    rails.tar) log "copy storage"; tar cf - -C "$STATE/storage" . | gzip; finish ;;
  esac
  # NOTE: the script's own shell code runs for real, on the folders that stand for the volumes, with the
  # mv of $STUB/bin.
  shift
  local code=$1
  shift
  code=${code//\/app\/storage/$STATE/storage}
  code=${code//\/data\/dump.rdb/$STATE/redis.rdb}
  case $svc.$code in
    redis.*) name="restore redis" ;;
    *"tar xzf"*) name="unpack uploads" ;;
    *mv*) name="switch uploads" ;;
    *) name="delete old uploads" ;;
  esac
  log "$name"
  test ! -e "$STATE/leftover" || { echo "another container is writing to the volume" >&2; exit 1; }
  # NOTE: a script killed while it sends the snapshot closes the stdin of the container early.
  if test "$name" = "restore redis" && test -e "$STATE/short-stdin"; then exec < <(head -c 3); fi
  PATH="$STATE/bin:$PATH" sh -c "$code" "$@" || exit 1
  finish
}

compose() {
  local cmd=$1 svc services=""
  shift
  case $cmd in
    version) echo 5.5.1 ;;
    config)
      case "$*" in *--images*) exit 0 ;; esac
      cat "$STATE/config"
      ;;
    ps)
      for svc in "$@"; do :; done
      ! running "$svc" || echo "id-$svc"
      ;;
    stop)
      log "stop $*"
      for svc in "$@"; do rm -f "$STATE/running/$svc"; done
      finish
      ;;
    up)
      while test $# -gt 0; do
        case $1 in
          --wait-timeout) shift 2 ;;
          -*) shift ;;
          *) services="$services $1"; shift ;;
        esac
      done
      for svc in ${services:-postgres redis rails sidekiq caddy}; do
        up "$svc" || exit 1
      done
      ;;
    exec)
      while test "${1#-}" != "$1"; do
        test "$1" != -e || shift
        shift
      done
      svc=$1
      shift
      running "$svc" || { echo "service $svc is not running" >&2; exit 1; }
      case $svc in
        postgres) exec_postgres "$@" ;;
        redis) cat "$STATE/redis.rdb" ;;
        rails)
          case "$*" in
            *abort_if_pending*)
              if new_version && test -e "$STATE/migrates" && ! grep -q second "$STATE/db/chatwoot_production"; then
                echo "You have 1 pending migration"
                exit 1
              fi
              ;;
            *) echo '{"queue_services":"ok","data_services":"ok"}' ;;
          esac
          ;;
      esac
      ;;
    run) compose_run "$@" ;;
  esac
}

case $1 in
  compose) shift; compose "$@" ;;
  inspect) for id in "$@"; do :; done; printf '%s:%s\n' "$(env_of CHATWOOT_IMAGE)" "$(cat "$STATE/running/${id#id-}")" ;;
  ps)
    case "$*" in
      *oneoff=True*) ! test -e "$STATE/leftover" || echo leftover ;;
      *service=rails*) ! running rails || echo id-rails ;;
      *service=sidekiq*) ! running sidekiq || echo id-sidekiq ;;
    esac
    ;;
  rm) rm -f "$STATE/$3" ;;
  *) exit 0 ;;
esac
