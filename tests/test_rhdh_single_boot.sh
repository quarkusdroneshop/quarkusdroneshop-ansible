#!/usr/bin/env bash
# 作りたての Developer Hub を 1 回の起動で仕上げることを、偽の oc で試す。クラスタには接続しない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/script/developer-hub.sh"
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
sed -n '/^_apply_backstage_held() {/,/^}/p;/^_start_backstage() {/,/^}/p;/^_secrets_hash() /p;/^_booted_hash() /p;/^_mark_booted() /p;/^_restart_unless_booted() {/,/^}/p;/^restore_data() {/,/^}/p' "$S" > "$W/fn.sh"
. "$W/fn.sh"
sed -n '/^deploy() {/,/^}/p' "$S" > "$W/deploy"
RED=; GREEN=; BLUE=; YELLOW=; RESET=; RHDH_NAMESPACE=ns; REPO_ROOT="$ROOT"
SECRET=v1; MARK=""
oc() { echo "$*" >> "$W/log"; case "$*" in
    apply*) cat > "$W/applied" ;;
    "get deployment"*) echo 1 ;;
    "get secret secrets-rhdh"*jsonpath=\{.data\}*) echo "$SECRET" ;;
    "get secret secrets-rhdh"*booted*) [ -f "$W/mark" ] && cat "$W/mark" ;;
    "annotate secret"*) for a in "$@"; do case "$a" in rhdh-booted-hash=*) printf '%s' "${a#*=}" > "$W/mark" ;; esac; done ;;
    esac; }
_find_rhdh_dump() { echo "$W/dump"; }; latest_backup_dir() { echo "$W"; }
printf 'CREATE DATABASE backstage_plugin_catalog;\n' > "$W/dump"

_apply_backstage_held
check "レプリカ 0 で作る" grep -qx '    replicas: 0' "$W/applied"
: > "$W/log"; RHDH_HOLD=1 restore_data >/dev/null
check "復元は、起動させない" bash -c "! grep -q -- '--replicas=1' '$W/log'"
check "復元済みの印は付ける" grep -q 'rhdh-data-restored=' "$W/log"
: > "$W/log"; restore_data >/dev/null
check "手動の復元は、これまでどおり起動する" grep -q -- '--replicas=1' "$W/log"
: > "$W/log"; _start_backstage
check "Backstage CR で起動する" grep -q 'patch backstage developer-hub.*"replicas":1' "$W/log"
_mark_booted; : > "$W/log"; _restart_unless_booted >/dev/null
check "設定が同じなら、再起動しない" bash -c "! grep -q 'rollout restart' '$W/log'"
SECRET=v2; : > "$W/log"; _restart_unless_booted >/dev/null
check "設定が変わったら、再起動する" grep -q 'rollout restart' "$W/log"
n() { grep -n "$1" "$W/deploy" | head -1 | cut -d: -f1; }
a=$(n 'RHDH_HOLD=1 _auto_restore_data'); b=$(n 'RHDH_HOLD=1 system_token'); c=$(n '_start_backstage'); d=$(n '_wait_rhdh_rollout')
check "復元 → トークン → 起動 → 待つ、の順" test "$a" -lt "$b" -a "$b" -lt "$c" -a "$c" -lt "$d"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
