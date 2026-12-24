#!/bin/bash
# Keycloak クライアント rhdh-scaffolder のシークレット。こちらで値を決めて、Developer Hub (developer-hub.sh) と
# Keycloak (aiagent.sh) の両方に入れる。値は画面に出さない (呼ぶ側は $(...) で受ける)。
#   優先順: 環境変数 RHDH_SCAFFOLDER_CLIENT_SECRET → .droneshop/secrets.env → 新しく作って secrets.env に保存
scaffolder_secret() {
    local root dir f v="${RHDH_SCAFFOLDER_CLIENT_SECRET:-}"
    root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    dir="${DRONESHOP_STATE_DIR:-${STATE_DIR:-$root/.droneshop}}"; f="$dir/secrets.env"
    [ -n "$v" ] || { [ -f "$f" ] && v="$(sed -n 's/^RHDH_SCAFFOLDER_CLIENT_SECRET=//p' "$f" | tail -1)"; }
    if [ -z "$v" ]; then
        v="$(openssl rand -hex 32)" || return 1
        ( umask 077; mkdir -p "$dir" && { [ ! -s "$f" ] || [ -z "$(tail -c1 "$f")" ] || echo >> "$f"; } \
            && printf 'RHDH_SCAFFOLDER_CLIENT_SECRET=%s\n' "$v" >> "$f" ) || return 1
    fi
    case "$v" in *[!A-Za-z0-9._~-]*) echo "RHDH_SCAFFOLDER_CLIENT_SECRET は、英数字と . _ ~ - だけにしてください" >&2; return 1 ;; esac
    printf '%s' "$v"
}
