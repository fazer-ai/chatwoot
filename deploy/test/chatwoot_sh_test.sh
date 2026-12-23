#!/usr/bin/env bash
# Tests of deploy/chatwoot.sh that need no Docker: bash deploy/test/chatwoot_sh_test.sh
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

test "$FAILS" -eq 0 || { echo "$FAILS failed"; exit 1; }
echo "all passed"
