#!/bin/bash
# =============================================================================
# script/lib/cluster-guard.sh
# 接続先クラスターの取り違え防止。kubeconfig のファイルごとに、初回の接続先 (API サーバー) を
# 記録し、2 回目以降に違うサーバーを指していたら、処理を止める。
#
# 例: KUBECONFIG=.droneshop/kubeconfig-DH を、別のクラスターの `oc login` が書き換えると、
#     実行中や次回のスクリプトが、別のクラスターにビルドや削除の命令を送ってしまう。
#
# 使い方 (各スクリプトで、oc のログイン確認のあとに):
#     source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard
#
# 環境変数:
#   EXPECT_API_SERVER=https://api...:6443   記録を使わず、この接続先だけを許す (CI などの固定用)
#   ACCEPT_CLUSTER_CHANGE=1                 接続先が変わったことを承知で、新しい接続先を記録し直す
#                                           (sandbox を入れ替えたときなど)
#   CLUSTER_GUARD_PROMPT=0                  端末があっても、接続先の変更を、画面で聞かない (既定は、端末なら聞く)
#   CLUSTER_GUARD=off                       確認をしない (非推奨)
#   CLUSTER_GUARD_DIR=<dir>                 記録の置き場所 (既定: <repo>/.droneshop。Git の管理外)
# =============================================================================

# 記録の置き場 / kubeconfig の鍵 (絶対パス) / 記録の読み書き。droneshop.sh の init も使う
cluster_guard_dir() { echo "${CLUSTER_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.droneshop}"; }
cluster_guard_key() { local k="${1%%:*}"; echo "$(cd "$(dirname "$k")" 2>/dev/null && pwd)/$(basename "$k")"; }
cluster_guard_get() { # <kubeconfig>  → 記録済みの接続先 (無ければ空)
    awk -F'\t' -v k="$(cluster_guard_key "$1")" '$1==k {v=$2} END {print v}' "$(cluster_guard_dir)/expected-servers" 2>/dev/null || true
}
cluster_guard_set() { # <kubeconfig> <server>  → 記録し直す
    local dir store key tmp; dir="$(cluster_guard_dir)"; store="$dir/expected-servers"; key="$(cluster_guard_key "$1")"
    mkdir -p "$dir" 2>/dev/null || return 1
    tmp="$(mktemp)"; { awk -F'\t' -v k="$key" '$1!=k' "$store" 2>/dev/null || true; printf '%s\t%s\n' "$key" "$2"; } > "$tmp" && mv "$tmp" "$store"
}

cluster_guard() {
    [ "${CLUSTER_GUARD:-on}" = off ] && return 0
    local server key dir store expected tmp
    server="$(oc whoami --show-server 2>/dev/null)" || return 0     # 未ログインは、各スクリプト側の確認に任せる
    [ -n "$server" ] || return 0

    if [ -n "${EXPECT_API_SERVER:-}" ]; then
        if [ "${EXPECT_API_SERVER%/}" = "${server%/}" ]; then return 0; fi
        echo "エラー: 接続先が EXPECT_API_SERVER と違います。" >&2
        echo "  期待: ${EXPECT_API_SERVER}" >&2; echo "  実際: ${server}" >&2
        exit 1
    fi

    key="${KUBECONFIG:-$HOME/.kube/config}"; key="${key%%:*}"
    key="$(cd "$(dirname "$key")" 2>/dev/null && pwd)/$(basename "$key")"
    dir="${CLUSTER_GUARD_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.droneshop}"
    store="${dir}/expected-servers"
    mkdir -p "$dir" 2>/dev/null || return 0

    expected="$(awk -F'\t' -v k="$key" '$1==k {v=$2} END {print v}' "$store" 2>/dev/null || true)"
    _cg_record() {
        tmp="$(mktemp)"; { awk -F'\t' -v k="$key" '$1!=k' "$store" 2>/dev/null || true; printf '%s\t%s\n' "$key" "$server"; } > "$tmp" && mv "$tmp" "$store"
    }
    if [ -z "$expected" ]; then
        _cg_record
        echo "接続先を記録しました: ${server}  (kubeconfig: ${key})"
        return 0
    fi
    if [ "${expected%/}" = "${server%/}" ]; then return 0; fi
    if [ "${ACCEPT_CLUSTER_CHANGE:-0}" = 1 ]; then
        _cg_record
        echo "接続先の変更を受け入れました: ${expected} → ${server}"
        return 0
    fi
    # 端末で実行しているときは、画面で聞く (新しく作り直したクラスターなら、y)。既定は、N (止める)
    if [ -t 0 ] && [ "${CLUSTER_GUARD_PROMPT:-1}" != 0 ]; then
        {
            echo "接続先のクラスターが、前回と違います。"
            echo "  kubeconfig: ${key}"
            echo "  記録済み  : ${expected}"
            echo "  いまの接続先: ${server}"
        } >&2
        local ans=""
        read -rp "新しく作り直したクラスターですか (y: 記録を更新して続ける / N: 止める) [y/N]: " ans >&2
        case "$ans" in
            y|Y|yes|YES) _cg_record; echo "接続先の変更を受け入れました: ${expected} → ${server}"; return 0 ;;
        esac
    fi
    {
        echo "エラー: 接続先のクラスターが、前回と違います。別のクラスターへの誤操作を防ぐため、止めました。"
        echo "  kubeconfig: ${key}"
        echo "  記録済み  : ${expected}"
        echo "  いまの接続先: ${server}"
        echo "  元のクラスターに戻すか (oc login)、作り直したクラスターなら ./droneshop.sh init で、そのサイトを登録し直してください (または ACCEPT_CLUSTER_CHANGE=1 を付けて再実行)。"
    } >&2
    exit 1
}
