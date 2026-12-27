#!/usr/bin/env bash
# B・C の構築で、仮名化の秘密の値を A から受け取ることを試す (偽の oc_site)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
fn="$(sed -n '/^load_pseudonym_secret() {/,/^}/p' "$ROOT/droneshop.sh")"
run() { # run <site> <A の値 (base64 前)> [指定済みの値] [dry-run]
    ( DRY_RUN="${4:-0}"; DEMO_NS=ns; unset PSEUDONYM_SECRET; [ -z "${3:-}" ] || PSEUDONYM_SECRET="$3"
      A="$2"; warn() { echo "warn" >&2; }; oc_site() { [ -n "$A" ] && printf %s "$A" | base64; }
      eval "$fn"; load_pseudonym_secret "$1" 2>/dev/null; printf %s "${PSEUDONYM_SECRET:-}" )
}
check "B は A の値を使う" test "$(run B aaa)" = aaa
check "C は A の値を使う" test "$(run C aaa)" = aaa
check "A では読まない" test -z "$(run A aaa)"
check "指定した値を優先する" test "$(run B aaa given)" = given
check "dry-run では読まない" test -z "$(run B aaa '' 1)"
check "A に無ければ、空のまま進む" test -z "$(run B '')"
check "platform と dataproducts の両方で使う" test "$(grep -c '( load_pseudonym_secret "$site"; in_site' "$ROOT/droneshop.sh")" = 2
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
