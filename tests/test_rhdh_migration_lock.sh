#!/usr/bin/env bash
# RHDH のロールアウトが失敗したら、ロック表の余分な行を消して、一度だけやり直す
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
YELLOW=""; RESET=""; RHDH_NAMESPACE=ns
for f in _fix_migration_locks _wait_rhdh_rollout; do
    # macOS の bash 3.2 は、"$( )" の中の {…,…} をブレース展開するので、式は変数に入れる
    expr="/^$f() {/,/^}/p"
    body=$(sed -n "$expr" "$ROOT/script/developer-hub.sh")
    eval "$body"
done

# 偽の psql: DUP=1 のときだけ、1 行消える
cat > "$T/psql" <<'SH'
#!/bin/sh
case "$*" in
    *pg_database*) echo backstage_plugin_catalog ;;
    *pg_tables*)   echo x__knex_migrations_lock ;;
    *delete*)      echo "DELETE ${DUP:-0}" ;;
esac
SH
chmod +x "$T/psql"
# 偽の oc: exec は、Pod の中のスクリプトを手元で実行する。status は FAILS 回だけ失敗する
oc() {
    case "$1 $2" in
        "exec -n") shift 5; PATH="$T:$PATH" "$@" ;;
        "rollout status") local n; n=$(cat "$T/n"); echo $((n-1)) > "$T/n"; [ "$n" -le 0 ] ;;
        "rollout restart") echo restart >> "$T/log" ;;
    esac
}

fail=0
check() { if eval "$2"; then echo "OK: $1"; else echo "NG: $1"; fail=1; fi; }
run() { echo "$1" > "$T/n"; : > "$T/log"; DUP=$2; export DUP; _wait_rhdh_rollout >/dev/null; }
run 0 0; rc=$?; check "成功なら、何もしない"                 '[ $rc = 0 ] && [ ! -s "$T/log" ]'
run 1 1; rc=$?; check "余分な行があれば、消して再起動する"   '[ $rc = 0 ] && grep -q restart "$T/log"'
run 1 0; rc=$?; check "原因が違えば、再起動せず失敗にする"   '[ $rc != 0 ] && [ ! -s "$T/log" ]'
run 2 1; rc=$?; check "やり直しても失敗なら、失敗にする"     '[ $rc != 0 ]'
exit $fail
