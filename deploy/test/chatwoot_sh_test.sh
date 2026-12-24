#!/usr/bin/env bash
# Tests of deploy/chatwoot.sh that need no Docker: bash deploy/test/chatwoot_sh_test.sh
# The cycle (update, backup, restore, and each of them interrupted) runs on docker_stub.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../chatwoot.sh"
FAILS=0
ok() { printf 'ok   %s\n' "$1"; }
ko() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }
expect_eq() { if test "$2" = "$3"; then ok "$1"; else ko "$1 (expected [$3], got [$2])"; fi; }
# NOTE: each check runs in a subshell, since `die` exits.
# shellcheck source=/dev/null
lib() { (CHATWOOT_SH_LIB=1 source "$SCRIPT" && "$@") 2>&1; }
run() { bash "$SCRIPT" "$@" 2>&1; }

test -f "$SCRIPT" || { echo "FAIL deploy/chatwoot.sh does not exist"; exit 1; }

expect_eq "the newest tag compares numbers, not text" \
  "$(lib newest_tag "$(printf 'v4.9.0-fazer-ai.9\nv4.20.3-fazer-ai.99\nv4.20.3-fazer-ai.162\nv4.10.1-fazer-ai.200')")" "v4.20.3-fazer-ai.162"
expect_eq "the newest tag ignores latest and malformed tags" \
  "$(lib newest_tag "$(printf 'latest\nv4.20.3-fazer-ai-pro.182\nmain\nv4.20.3-fazer-ai-pro.7')")" "v4.20.3-fazer-ai-pro.182"

expect_eq "a hotfix .P comes after its build and before the next" \
  "$(lib newest_tag "$(printf 'v4.20.3-fazer-ai.158\nv4.20.3-fazer-ai.158.2\nv4.20.3-fazer-ai.158.10\nv4.20.2-fazer-ai.200')")" "v4.20.3-fazer-ai.158.10"
expect_eq "a later build wins over a hotfix of an earlier one" \
  "$(lib newest_tag "$(printf 'v4.20.3-fazer-ai.158.2\nv4.20.3-fazer-ai.162')")" "v4.20.3-fazer-ai.162"
if lib check_tag v4.20.3-fazer-ai.158.2 free >/dev/null; then ok "a hotfix tag is accepted"; else ko "a hotfix tag is accepted"; fi
if lib check_tag v4.20.3-fazer-ai.162 free >/dev/null; then ok "a Free tag is accepted"; else ko "a Free tag is accepted"; fi
if lib check_tag latest free >/dev/null; then ko "latest is refused"; else ok "latest is refused"; fi
if lib check_tag v4.20.3-fazer-ai.162 pro >/dev/null; then ko "a Free tag is refused for Pro"; else ok "a Free tag is refused for Pro"; fi
if lib check_tag v4.20.3-fazer-ai-pro.182 pro >/dev/null; then ok "a Pro tag is accepted"; else ko "a Pro tag is accepted"; fi
if lib check_domain https://chat.example.com >/dev/null; then ko "a URL is refused as domain"; else ok "a URL is refused as domain"; fi
if lib check_domain chat.example.com/x >/dev/null; then ko "a path is refused in the domain"; else ok "a path is refused in the domain"; fi
if lib check_domain chat.example.com >/dev/null; then ok "a host is accepted as domain"; else ko "a host is accepted as domain"; fi
if lib check_tag v4.20.0-fazer-ai.150 free >/dev/null; then ok "the first Free version supported is accepted"; else ko "the first Free version supported is accepted"; fi
if lib check_tag v4.20.0-fazer-ai-pro.171 pro >/dev/null; then ok "the first Pro version supported is accepted"; else ko "the first Pro version supported is accepted"; fi
if lib check_tag v4.19.0-fazer-ai.149 free >/dev/null; then ko "an older Free version is refused"; else ok "an older Free version is refused"; fi
if lib check_tag v4.19.0-fazer-ai-pro.170 pro >/dev/null; then ko "an older Pro version is refused"; else ok "an older Pro version is refused"; fi
if lib check_tag v4.20.3-fazer-ai.162-x free >/dev/null; then ko "a tag with a suffix is refused"; else ok "a tag with a suffix is refused"; fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf 'A=1\nB=2\nA=3\n' >"$tmp/env"
lib env_set A new "$tmp/env" >/dev/null
expect_eq "env_set leaves one value" "$(grep -c '^A=' "$tmp/env")" "1"
expect_eq "env_get reads the value set" "$(lib env_get A "$tmp/env")" "new"
expect_eq "env_set keeps the file private" "$(stat -c %a "$tmp/env" 2>/dev/null || stat -f %Lp "$tmp/env")" "600"

mkdir -p "$tmp/api/repos/fazer-ai/chatwoot/releases"
printf '{\n  "url": "x",\n  "tag_name": "v4.20.3-fazer-ai.162",\n  "name": "v4.20.3-fazer-ai.162"\n}\n' >"$tmp/api/repos/fazer-ai/chatwoot/releases/latest"
expect_eq "the newest Free release comes from the public fork's releases" \
  "$(CHATWOOT_SH_GITHUB_API="file://$tmp/api" lib latest_free)" "v4.20.3-fazer-ai.162"
printf '{"url":"x","tag_name":"v4.20.3-fazer-ai.158.2","name":"y"}' >"$tmp/api/repos/fazer-ai/chatwoot/releases/latest"
expect_eq "the newest Free release reads compact JSON too" \
  "$(CHATWOOT_SH_GITHUB_API="file://$tmp/api" lib latest_free)" "v4.20.3-fazer-ai.158.2"

out=$(run install --edition free --version v4.20.3-fazer-ai-pro.182 --domain chat.example.com --dir "$tmp/x")
case $out in *"is a pro version and --edition is free"*) ok "a Pro tag with --edition free is refused" ;; *) ko "a Pro tag with --edition free is refused: $out" ;; esac
out=$(run frobnicate)
case $out in *"unknown command"*) ok "an unknown command is refused" ;; *) ko "an unknown command is refused: $out" ;; esac

# --- The cycle, on a stub of docker ---------------------------------------------------------------------

V1=v4.20.3-fazer-ai.162
V2=v4.20.3-fazer-ai.165
command -v sha256sum >/dev/null || command -v shasum >/dev/null || { echo "FAIL no sha256 tool"; exit 1; }
mkdir -p "$tmp/bin"
ln -s "$HERE/docker_stub.sh" "$tmp/bin/docker"

# NOTE: a running installation on V1 whose data says A, and the backup file $B, whose data says B. The
# folder ab and the file both are in the two, with other content; only-a and only-b are in one each.
setup() {
  rm -rf "$tmp/stub" "$tmp/chat" "$tmp/backups"
  mkdir -p "$tmp/stub"/{db,storage/ab,running,broken,bin}
  export STUB="$tmp/stub"
  echo 'data B' >"$STUB/db/chatwoot_production"
  echo 'queues B' >"$STUB/redis.rdb"
  echo 'file B' >"$STUB/storage/ab/file"
  echo 'both B' >"$STUB/storage/both"
  echo 'only B' >"$STUB/storage/only-b"
  # NOTE: an mv that refuses to put aside the entry named in no-mv, and kills the script after the move number
  # kill-mv, both files of the stub.
  cat >"$STUB/bin/mv" <<'MV'
#!/bin/sh
if test -e "$STUB/no-mv" && test "$(basename "$1") $2" = "$(cat "$STUB/no-mv") .restore-old/"; then echo "mv: $1: Operation not permitted" >&2; exit 1; fi
/bin/mv "$@" || exit 1
test -e "$STUB/kill-mv" || exit 0
echo x >>"$STUB/moves"
if test "$(wc -l <"$STUB/moves")" -eq "$(cat "$STUB/kill-mv")"; then kill -9 "$(cat "$STUB/pid")"; kill -9 "$PPID"; fi
MV
  chmod +x "$STUB/bin/mv"
  config "" "" >"$STUB/config"
  sh_ install --version "$V1" --domain chat.example.com --email a@example.com >"$tmp/out" || { cat "$tmp/out"; return 1; }
  sh_ backup >"$tmp/out" || { cat "$tmp/out"; return 1; }
  B=$(sed -n 's/^backup: //p' "$tmp/out")
  echo 'data A' >"$STUB/db/chatwoot_production"
  echo 'queues A' >"$STUB/redis.rdb"
  echo 'file A' >"$STUB/storage/ab/file"
  echo 'both A' >"$STUB/storage/both"
  rm "$STUB/storage/only-b"
  echo 'only A' >"$STUB/storage/only-a"
  : >"$STUB/log"
}
# NOTE: what `docker compose config` prints, with one more line in the environment of each service.
config() {
  local svc extra
  echo "services:"
  for svc in rails sidekiq; do
    extra=$1
    test "$svc" = rails || extra=$2
    printf '  %s:\n    command:\n      - x\n    environment:\n' "$svc"
    # NOTE: a later line of a multi-line value is not a setting.
    printf '      BANNER: |-\n        x\n        DATABASE_URL: postgres://elsewhere/db\n'
    test -z "$extra" || printf '      %s\n' "$extra"
    printf '      NODE_ENV: production\n      POSTGRES_DATABASE: chatwoot_production\n'
    case $extra in POSTGRES_HOST*) ;; *) echo '      POSTGRES_HOST: postgres' ;; esac
    echo '      POSTGRES_PORT: "5432"'
    case $extra in REDIS_URL*) ;; *) echo '      REDIS_URL: redis://redis:6379' ;; esac
    printf '    image: x\n'
  done
  printf 'networks:\n  default:\n    name: chat_default\n'
}
sh_() {
  PATH="$tmp/bin:$PATH" bash -c 'echo $$ >"$STUB/pid"; exec bash "$@"' _ "$SCRIPT" "$@" --dir "$tmp/chat" --backup-dir "$tmp/backups" 2>&1
}
# NOTE: runs it with the status of the script in CODE and the output in OUT.
try() { OUT=$(sh_ "$@" 2>&1); CODE=$?; }
has_all() {
  local letter=$1
  grep -qrx "file $letter" "$STUB/storage" && grep -qrx "both $letter" "$STUB/storage" && grep -qrx "only $letter" "$STUB/storage"
}
db_is() { grep -qx "data $1" "$STUB/db/chatwoot_production" 2>/dev/null; }
# NOTE: exactly the data of LETTER, running VERSION, with nothing left over.
state_is() {
  local letter=$1 version=$2 other=a
  test "$letter" = A || other=b
  db_is "$letter" && test "$(ls "$STUB/db")" = chatwoot_production &&
    grep -qx "queues $letter" "$STUB/redis.rdb" &&
    test "$(cat "$STUB/storage/ab/file" "$STUB/storage/both" | tr '\n' ' ')" = "file $letter both $letter " &&
    test "$(ls -A "$STUB/storage" | tr '\n' ' ')" = "ab both only-$other " &&
    test "$(sort -u "$STUB"/running/{caddy,rails,sidekiq} | tr '\n' ' ')" = "$version " &&
    test "$(ls "$STUB/running" | tr '\n' ' ')" = "caddy postgres rails redis sidekiq " &&
    test "$(sed -n 's/^CHATWOOT_VERSION=//p' "$tmp/chat/.env")" = "$version"
}
describe() { printf '%s' "$OUT" | tail -n 3; (cd "$STUB" && ls running db storage storage/.restore-* 2>/dev/null; tail -n 30 log); }
check() { local name=$1; shift; if "$@"; then ok "$name"; else ko "$name"; describe; fi; }
started() { grep -q "^start $1" "$STUB/log"; }
not() { ! "$@"; }

setup || exit 1
try restore "$B" --yes
check "a restore puts back the database, the uploads and the queues" state_is B "$V1"
check "a restore starts Caddy last" test "$(grep '^start' "$STUB/log" | tail -n 1)" = "start caddy $V1"

setup
touch "$STUB/sessions"
try restore "$B" --yes
check "a restore ends the open sessions, which would refuse the rename" state_is B "$V1"

# NOTE: at no point of a restore that dies are the data of before gone while the backup is not in place,
# and the same command finishes it.
at=0
while at=$((at + 1)); setup; STUB_KILL_AT=$at try restore "$B" --yes; test "$CODE" -eq 137; do
  point=$(tail -n 1 "$STUB/log")
  check "restore killed after \"$point\": there is a chatwoot_production" test -s "$STUB/db/chatwoot_production"
  check "restore killed after \"$point\": one whole set of uploads is there" eval 'has_all A || has_all B'
  case $point in *caddy*) ;; *) check "restore killed after \"$point\": Caddy is down" test ! -e "$STUB/running/caddy" ;; esac
  try restore "$B" --yes
  check "restore killed after \"$point\": the same command finishes it" state_is B "$V1"
done
check "a restore was killed after each of its calls, up to the last" eval 'test "$at" -gt 10 && state_is B "$V1"'
for move in 1 2 3 4 5 6; do
  setup
  echo "$move" >"$STUB/kill-mv"
  try restore "$B" --yes
  check "restore killed at move $move of the uploads: it did not finish" test "$CODE" -eq 137
  check "restore killed at move $move of the uploads: both sets are whole" eval 'has_all A && has_all B'
  rm "$STUB/kill-mv"
  try restore "$B" --yes
  check "restore killed at move $move of the uploads: the same command finishes it" state_is B "$V1"
done

setup
STUB_KILL="^switch uploads" try restore "$B" --yes
: >"$STUB/log"
try backup
check "a backup is refused after a restore that stopped halfway" test "$CODE" -eq 1
check "the refusal names the file to restore again" eval 'case $OUT in *"restore $B"*) true ;; *) false ;; esac'
try update --version "$V2"
check "an update is refused after a restore that stopped halfway" test "$CODE" -eq 1
check "neither started nor stopped anything" not grep -Eq '^(start|stop)' "$STUB/log"

setup
touch "$STUB/short-stdin"
try restore "$B" --yes
check "a Redis snapshot that arrives cut short does not replace the live one" grep -qx "queues A" "$STUB/redis.rdb"

setup
touch "$STUB/leftover"
try restore "$B" --yes
check "a restore removes the container that a killed one left writing to the volumes" state_is B "$V1"

setup
mv "$STUB/db/chatwoot_production" "$STUB/db/chatwoot_restore"
rm -f "$STUB"/running/{caddy,rails,sidekiq,redis}
try restore "$B" --yes
check "a restore works without a chatwoot_production" state_is B "$V1"

setup
mv "$STUB/db/chatwoot_production" "$STUB/db/chatwoot_restore"
STUB_KILL="^switch uploads" try restore "$B" --yes
try update --version "$V1"
check "a restore without a chatwoot_production leaves the mark too when it stops halfway" \
  eval 'test "$CODE" -eq 1 && test ! -e "$STUB/running/rails" && has_all A'
try restore "$B" --yes
check "and the same command finishes it" state_is B "$V1"

# NOTE: flock is on every Linux server, and not on a Mac.
if command -v flock >/dev/null; then
  setup
  for cmd in "backup" "update --version $V2" "restore $B --yes"; do
    # shellcheck disable=SC2086
    OUT=$(exec 8<"$tmp/chat" && flock 8 && sh_ $cmd 8<&-)
    CODE=$?
    check "${cmd%% *} is refused while another chatwoot.sh runs on the folder" eval 'test "$CODE" -eq 1 && test ! -s "$STUB/log"'
  done
else
  echo "skip the lock on the folder: no flock here"
fi

for entry in ab both; do
  setup
  echo "$entry" >"$STUB/no-mv"
  try restore "$B" --yes
  check "a restore fails when the upload $entry cannot be moved" test "$CODE" -eq 1
  check "no upload is lost when $entry cannot be moved" eval 'has_all A && has_all B'
  check "Chatwoot stays stopped when $entry cannot be moved" not started rails
  rm "$STUB/no-mv"
  try restore "$B" --yes
  check "the same restore finishes once $entry can be moved" state_is B "$V1"
done

setup
STUB_KILL="^switch uploads" try restore "$B" --yes
STUB_KILL="^unpack uploads" try restore "$B" --yes
check "a retry that is killed too keeps the data of before the first restore" \
  eval 'has_all A && grep -qx "data A" "$STUB/db/chatwoot_old"'

setup
STUB_FAIL="^pg_restore" try restore "$B" --yes
check "a dump that does not restore changes nothing" eval 'test "$CODE" -eq 1 && db_is A && has_all A'
try update --version "$V1"
check "and the command it names starts the installation again" state_is A "$V1"

setup
touch "$STUB/migrates"
try update --version "$V2"
check "an update migrates and runs the new version" eval 'grep -qx "migration second" "$STUB/db/chatwoot_production" && test "$(cat "$STUB/running/sidekiq")" = "$V2"'
check "an update starts Rails, Sidekiq and Caddy in this order" \
  test "$(grep -E '^start' "$STUB/log" | awk '{ print $2 }' | tr '\n' ' ')" = "rails sidekiq caddy "

setup
touch "$STUB/migrates" "$STUB/broken/migration"
try update --version "$V2"
check "a migration that fails puts the backup back" state_is A "$V1"
check "and the new worker never started" not grep -q "^start sidekiq $V2" "$STUB/log"

setup
touch "$STUB/migrates" "$STUB/broken/migration"
try update --version "$V2" --no-backup
check "without a backup, a failed update stays stopped" eval 'test "$CODE" -eq 1 && test ! -e "$STUB/running/rails"'
: >"$STUB/log"
try update --version "$V2"
check "the same update again fails while the migration is broken" test "$CODE" -eq 1
check "the same update again starts neither Sidekiq nor Caddy" eval '! started sidekiq && ! started caddy'
check "the same update again leaves Chatwoot stopped" test ! -e "$STUB/running/rails"
rm -r "$tmp/backups"
try update --version "$V2"
check "and says so when no backup was ever taken" eval 'case $OUT in *"Chatwoot stays stopped"*) true ;; *) false ;; esac'
rm "$STUB/broken/migration"
: >"$STUB/log"
try update --version "$V2"
check "the same update works once the migration is fixed" test "$CODE" -eq 0
check "and starts Caddy last" test "$(tail -n 1 "$STUB/log")" = "start caddy $V2"

setup
touch "$STUB/migrates" "$STUB/broken/migration"
STUB_KILL="start rails" try update --version "$V2"
rm "$STUB/broken/migration"
try update --version "$V2"
check "an interrupted update runs again the migration that its Rails left pending" \
  eval 'test "$CODE" -eq 0 && grep -qx "migration second" "$STUB/db/chatwoot_production"'

at=0
while at=$((at + 1)); setup; touch "$STUB/migrates"; STUB_KILL_AT=$at try update --version "$V2"; test "$CODE" -eq 137; do
  point=$(tail -n 1 "$STUB/log")
  try update --version "$V2"
  check "update killed after \"$point\": the same command finishes it" state_is A "$V2"
done
check "an update was killed after each of its calls, up to the last" eval 'test "$at" -gt 5 && state_is A "$V2"'

setup
echo "# from another version of this script" >>"$tmp/chat/compose.yaml"
try update --version "$V2"
check "an edited compose.yaml is refused" test "$CODE" -eq 1
lib write_compose "$tmp/chat/compose.yaml"
lib env_set COMPOSE_SUM 1-1 "$tmp/chat/.env"
try update --version "$V2"
check "the compose.yaml of an update that stopped before recording it is accepted" test "$CODE" -eq 0

setup
mkdir "$tmp/chat/compose.yaml.new"
try update --version "$V2"
check "an update that cannot write compose.yaml starts the old version again" eval 'test "$CODE" -eq 1 && state_is A "$V1"'

setup
touch "$STUB/broken/worker"
try update --version "$V2"
check "an update whose new worker started and failed stays on the new version" \
  test "$(sed -n 's/^CHATWOOT_VERSION=//p' "$tmp/chat/.env")" = "$V2"
check "and stays stopped" eval 'test "$CODE" -eq 1 && test "$(ls "$STUB/running" | tr "\n" " ")" = "postgres redis "'
check "and the old version did not start" not grep -Eq "^start .* $V1" "$STUB/log"
: >"$STUB/log"
try update --version "$V2"
check "the same update again leaves Caddy down" eval 'test "$CODE" -eq 1 && ! started caddy && test ! -e "$STUB/running/sidekiq"'

for extra in "DATABASE_URL: postgres://u:s3cret@db.example.com/x" "REDIS_SENTINELS: s1.example.com:26379" \
  "POSTGRES_HOST: db.example.com" "REDIS_URL: redis://:s3cret@redis.example.com:6379" \
  "WAC_DATABASE_URL: postgres://u:s3cret@postgres/pairings" \
  "WAC_DATABASE_URL: postgres://u:s3cret@postgres/chatwoot_production?host=db.example.com"; do
  setup
  config "" "$extra" >"$STUB/config"
  for cmd in "backup" "update --version $V2" "restore $B --yes"; do
    # shellcheck disable=SC2086
    try $cmd
    check "${cmd%% *} refuses ${extra%%:*} out of the stack, set on the worker alone" \
      eval 'test "$CODE" -eq 1 && test ! -s "$STUB/log" && test "$(ls "$tmp/backups" | wc -l)" -eq 1'
    check "and does not print its value" eval 'case $OUT in *s3cret*) false ;; *"${extra%%:*}"*) true ;; *) false ;; esac'
  done
done
for extra in 'DATABASE_URL: ""' "REDIS_SENTINELS: null" "REDIS_URL: redis://redis:6379/0" \
  "WAC_DATABASE_URL: postgres://postgres:x@postgres:5432/chatwoot_production?search_path=whatsapp_connector"; do
  setup
  config "$extra" "$extra" >"$STUB/config"
  try backup
  check "backup accepts $extra" test "$CODE" -eq 0
done

setup
mkdir "$tmp/old"
tar xf "$B" -C "$tmp/old"
echo v4.19.0-fazer-ai.149 >"$tmp/old/version"
(cd "$tmp/old" && lib sha256 database.dump storage.tar.gz redis.rdb version >SHA256SUMS && tar cf "$tmp/old.tar" -- *)
for cmd in "restore $tmp/old.tar --yes" "update --version v4.19.0-fazer-ai.149 --yes"; do
  # shellcheck disable=SC2086
  try $cmd
  check "${cmd%% *} refuses a version older than the first supported, before touching anything" \
    eval 'test "$CODE" -eq 1 && test ! -s "$STUB/log" && case $OUT in *"is older than"*) true ;; *) false ;; esac'
done
rm -rf "$tmp/chat"
try install --version v4.17.0-fazer-ai.100 --domain chat.example.com --email a@example.com
check "install refuses a version older than the first supported" eval 'test "$CODE" -eq 1 && test ! -e "$tmp/chat"'

test "$FAILS" -eq 0 || { echo "$FAILS failed"; exit 1; }
echo "all passed"
