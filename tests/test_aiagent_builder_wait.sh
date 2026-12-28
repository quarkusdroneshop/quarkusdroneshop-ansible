#!/usr/bin/env bash
# _wait_builder_sa: builder の pull 用 Secret ができるまで待ち、できなければ失敗する
set -u
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
sed -n '/^_wait_builder_sa() {/,/^}/p' script/aiagent.sh > "$tmp/fn.sh"
fail=0
run() { # <何回目から Secret があるか> <試行上限>
    echo 0 > "$tmp/n"
    ( RED=''; RESET=''; AI_AGENT_NAMESPACE=ns; BUILDER_WAIT_TRIES="$2"; BUILDER_WAIT_INTERVAL=0; READY_AT="$1"
      oc() { local n; n=$(( $(cat "$tmp/n") + 1 )); echo "$n" > "$tmp/n"; [ "$n" -ge "$READY_AT" ] && echo builder-dockercfg-x; return 0; }
      . "$tmp/fn.sh"; _wait_builder_sa >/dev/null 2>&1 )
}
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "NG   $1 (期待 $2, 実際 $3)"; fail=1; fi; }
run 1 5;  check "すぐにある" 0 $?
run 4 5;  check "少し遅れてできる" 0 $?
run 99 3; check "できなければ失敗" 1 $?
[ "$(grep -c '_wait_builder_sa || return 1' script/aiagent.sh)" = 2 ]; check "ビルド前と配備前に呼ぶ" 0 $?
exit $fail
