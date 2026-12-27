#!/usr/bin/env bash
# skupper site update がぶつかって失敗しても再試行し、直らなければ止まることを試す (偽の skupper)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
fn="$(sed -n '/^_skupper_enable_link_access() {/,/^}/p' "$ROOT/script/ocpdeploy.sh")"
run() { # run <失敗する回数>
    : > "$W/log"
    (FAILS="$1"; SKUPPER_RETRY_WAIT=0
     skupper() { echo "$*" >> "$W/log"; [ "$(wc -l < "$W/log")" -gt "$FAILS" ]; }
     eval "$fn"; _skupper_enable_link_access ns1) 2>/dev/null
}
run 0; check "1 回で成功" test "$? $(wc -l < "$W/log" | tr -d ' ')" = "0 1"
run 2; check "2 回失敗しても、3 回目で成功" test "$? $(wc -l < "$W/log" | tr -d ' ')" = "0 3"
run 99; check "10 回失敗したら止まる" test "$? $(wc -l < "$W/log" | tr -d ' ')" = "1 10"
check "直接の呼び出しは、残っていない" test "$(grep -c '^ *skupper site update --enable-link-access' "$ROOT/script/ocpdeploy.sh")" = 1
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
