#!/usr/bin/env bash
# =============================================================================
# runner.sh — Droneshop Runner (webui/) を、Podman のコンテナで動かす
#
#   ./runner.sh build            イメージを作る (oc・aws・git・python3 が入る。初回だけ)
#   ./runner.sh start            起動する (http://127.0.0.1:8765。ホストの 127.0.0.1 だけに公開)
#   ./runner.sh stop             止める
#   ./runner.sh restart          止めて、起動し直す (server.py を変えたとき)
#   ./runner.sh status           動いているか
#   ./runner.sh logs [-f]        コンテナのログ
#   ./runner.sh shell            コンテナの中で、bash を開く (調べもの用)
#   ./runner.sh host <droneshop.sh の引数>  ホストで droneshop.sh を実行する (platform ステージ用。例: ./runner.sh host up --only platform)
#   ./runner.sh login <A|B|C|DH|F>  ホストで、ブラウザでログインする (コンテナの中では、ブラウザが開けないため)
#
# 環境変数: RUNNER_PORT (既定 8765) / RUNNER_IMAGE / RUNNER_NAME / CONTAINER_CMD (podman か docker。既定: podman)
#
# 仕組み:
#   - リポジトリの 1 つ上のディレクトリ (quarkusdroneshop/) を /src にマウントする。droneshop.sh は、兄弟のリポジトリ
#     (datamesh-dataproducts など) を参照するため。.droneshop/ (kubeconfig・ログ・履歴) と clusters.env も、そこに残る。
#   - AWS のキーは、ホストの ~/.aws を /aws にマウントして共有する (画面の「AWS」タブで入れたキーも、ここに入る)。
#   - ホストの認証ファイル (registry.redhat.io の認証があるもの) は、読み取り専用で渡す。ファイル内のほかのレジストリの認証も、読める。
#   - 動かないもの: macOS のキーチェーン (keychain:<名前> の値)、platform ステージ (podman の入れ子)、ブラウザでのログイン。
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CTR="${CONTAINER_CMD:-podman}"
IMAGE="${RUNNER_IMAGE:-droneshop-runner:latest}"
NAME="${RUNNER_NAME:-droneshop-runner}"
PORT="${RUNNER_PORT:-8765}"
SRC="$(dirname "$ROOT")"
AWS_DIR="${RUNNER_AWS_DIR:-$HOME/.aws}"

say() { printf '\033[34m%s\033[0m\n' "$*"; }
ok()  { printf '\033[38;5;208m%s\033[0m\n' "$*"; }
err() { printf '\033[31m%s\033[0m\n' "$*" >&2; }
die() { err "$*"; exit 1; }

command -v "$CTR" >/dev/null 2>&1 || die "$CTR が見つかりません (brew install podman。docker を使うなら CONTAINER_CMD=docker)"
exists()  { "$CTR" container exists "$NAME" 2>/dev/null || "$CTR" inspect "$NAME" >/dev/null 2>&1; }
# Mac 側の受け付け役。画面の「イメージの公開 (Quay)」を、podman のある Mac で実行する
AGENT_DIR="$ROOT/.droneshop/publish-agent"
agent_pid() {
    local pid; pid="$(cat "$AGENT_DIR/pid" 2>/dev/null)" || return 1
    case "$(ps -p "$pid" -o command= 2>/dev/null)" in *"publish-agent.py serve $AGENT_DIR"*) echo "$pid" ;; *) return 1 ;; esac
}
agent_start() {
    agent_pid >/dev/null && return 0
    mkdir -p "$AGENT_DIR" && chmod 700 "$AGENT_DIR"
    rm -f "$AGENT_DIR/request.json" "$AGENT_DIR/cancel"
    nohup python3 "$ROOT/script/publish-agent.py" serve "$AGENT_DIR" >"$AGENT_DIR/agent.log" 2>&1 </dev/null &
    echo $! >"$AGENT_DIR/pid"
}
agent_stop() {
    local pid; pid="$(agent_pid)" || return 0
    kill "$pid" && rm -f "$AGENT_DIR/pid"
}
running() { [ "$("$CTR" inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; }

# ホストの認証ファイルのうち、registry.redhat.io の認証を持つものを出す (rhdh-deploy が使う)
redhat_auth_file() {
    local f
    for f in "$HOME/.config/containers/auth.json" "$HOME/.docker/config.json"; do
        [ -f "$f" ] && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
sys.exit(0 if d.get("auths",{}).get("registry.redhat.io",{}).get("auth") else 1)' "$f" 2>/dev/null && { echo "$f"; return 0; }
    done
    return 1
}

# コンテナの中で動かせない設定を、先に知らせる (起動はする)
preflight() {
    [ -d "$SRC/datamesh-dataproducts" ] || say "  (注) $SRC/datamesh-dataproducts が無いため、dataproducts などのステージは、動きません"
    if [ -f "$ROOT/clusters.env" ] && grep -qE '^[A-Z_]+=keychain:' "$ROOT/clusters.env"; then
        err "  (注) clusters.env に keychain:<名前> があります。コンテナの中では、macOS のキーチェーンが使えないため、その値は解決できず、droneshop.sh が止まります。"
        err "       ホストで droneshop.sh を動かすか、その項目を、環境変数 / ファイルで渡す形に変えてください。"
    fi
}

case "${1:-}" in
    build)
        say "イメージを作ります: $IMAGE (oc・aws を、ダウンロードします。数分かかります)"
        "$CTR" build -t "$IMAGE" -f "$ROOT/webui/Containerfile" "$ROOT/webui" || die "ビルドに失敗しました"
        ok "できました: $IMAGE" ;;
    start)
        "$CTR" image exists "$IMAGE" 2>/dev/null || "$CTR" image inspect "$IMAGE" >/dev/null 2>&1 || die "イメージがありません。先に ./runner.sh build"
        if running; then agent_start; ok "もう動いています: http://127.0.0.1:$PORT"; exit 0; fi
        exists && "$CTR" rm -f "$NAME" >/dev/null
        mkdir -p "$AWS_DIR" && chmod 700 "$AWS_DIR"
        preflight
        auth_args=()
        if auth="$(redhat_auth_file)"; then
            auth_args=(-v "$auth:/auth/registry-auth.json:ro" -e REGISTRY_AUTH_FILE=/auth/registry-auth.json)
        else
            say "  (注) registry.redhat.io の認証が無いため、rhdh-deploy は、コンテナでは失敗します (podman login registry.redhat.io のあと、restart)"
        fi
        # --userns=keep-id: マウントしたファイルを、ホストの自分のユーザーで読み書きする。label=disable: リポジトリの SELinux のラベルを変えない。
        "$CTR" run -d --name "$NAME" \
            --userns=keep-id --user "$(id -u):$(id -g)" --security-opt label=disable --security-opt no-new-privileges --cap-drop=ALL \
            -p "127.0.0.1:$PORT:$PORT" -e PORT="$PORT" -e TZ="${TZ:-$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')}" \
            ${auth_args[@]+"${auth_args[@]}"} \
            -v "$SRC:/src" -v "$AWS_DIR:/aws" -w /src/"$(basename "$ROOT")" \
            -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0='*' \
            "$IMAGE" >/dev/null || die "起動に失敗しました (./runner.sh logs で、理由を見てください)"
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null && { agent_start; ok "起動しました: http://127.0.0.1:$PORT"; exit 0; }
            sleep 1
        done
        err "起動を確認できません。ログ:"; "$CTR" logs --tail 20 "$NAME" >&2; exit 1 ;;
    stop)
        agent_stop
        if exists; then "$CTR" rm -f "$NAME" >/dev/null && ok "止めました"; else say "動いていません"; fi ;;
    restart) "$0" stop && "$0" start ;;
    status)
        if running; then ok "動いています: http://127.0.0.1:$PORT  (コンテナ $NAME / イメージ $IMAGE)"; else say "動いていません"; exit 1; fi ;;
    logs) shift; exists || die "コンテナがありません"; "$CTR" logs "$@" "$NAME" ;;
    shell) running || die "動いていません。先に ./runner.sh start"; exec "$CTR" exec -it "$NAME" bash ;;
    host)
        shift; [ $# -gt 0 ] || die "使い方: ./runner.sh host up --only platform [--site A]"
        say "ホストで実行します: droneshop.sh $*"
        exec "$ROOT/droneshop.sh" "$@" ;;
    login)
        site="${2:-}"; case "$site" in A|B|C|DH|F) ;; *) die "使い方: ./runner.sh login <A|B|C|DH|F>" ;; esac
        say "ホストで、ブラウザでログインします (結果の kubeconfig は、.droneshop/ に残り、コンテナからも使えます)"
        exec "$ROOT/droneshop.sh" login --web --site "$site" ;;
    *) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; [ -z "${1:-}" ] || exit 1 ;;
esac
