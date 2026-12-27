#!/bin/bash
# =============================================================================
# Script Name: gangi.sh
# Description: Gangi Performance Suite (負荷テストツール。datamesh-gangiperformancesuite/) を
#   OpenShift にデプロイする。本体と記録用ブラウザをバイナリビルドし、deploy/openshift.yaml を適用する。
#   リソース名と namespace は kaidan-load (アプリの内部名)。
#
# Usage:
#   ./script/gangi.sh deploy    - ビルドして (再) デプロイ
#   ./script/gangi.sh status    - 状態と URL を表示
#   ./script/gangi.sh cleanup   - 削除 (レポートを保存した PVC と Secret は残す。GANGI_PURGE=1 で namespace ごと削除)
#
# 環境変数 (任意):
#   GANGI_DIR             ソースの場所 (既定: ../datamesh-gangiperformancesuite)
#   GANGI_ALLOWED_HOSTS   負荷をかけてよいホスト (カンマ区切り)。未指定なら A サイトの web の Route
#   GANGI_PASSWORD        ログインのパスワード。Secret が無いときだけ使う。未指定なら自動生成
#   SITE_KUBECONFIG_A     A サイトの kubeconfig (droneshop.sh の gangi ステージが渡す)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC="${GANGI_DIR:-$REPO_ROOT/../datamesh-gangiperformancesuite}"
NS="kaidan-load"
APP="kaidan-load"

source "${SCRIPT_DIR}/lib/colors.sh"

case "${1:-}" in deploy|status|cleanup) ;; *) echo "使用方法: $0 {deploy|status|cleanup}"; exit 1 ;; esac

oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard

# 許可ホスト: 指定 > A サイトの web の Route > いま入っている値。どれも無ければ固定の許可は無し (画面で登録する)
allowed_hosts() {
    local h="${GANGI_ALLOWED_HOSTS:-}"
    if [ -z "$h" ] && [ -n "${SITE_KUBECONFIG_A:-}" ] && [ -f "${SITE_KUBECONFIG_A}" ]; then
        h="$(KUBECONFIG="$SITE_KUBECONFIG_A" oc get route web -n "${DEMO_NS:-quarkusdroneshop-demo}" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    fi
    [ -n "$h" ] || h="$(oc get configmap "$APP" -n "$NS" -o jsonpath='{.data.KAIDAN_ALLOWED_HOSTS}' 2>/dev/null || true)"
    echo "${h:--}"
}

# パスワードは画面やログに出さない。Secret があれば、そのまま使う
ensure_secret() {
    oc get secret kaidan-load-auth -n "$NS" &>/dev/null && return 0
    local pw="${GANGI_PASSWORD:-}"
    [ -n "$pw" ] || pw="$(openssl rand -base64 18)"
    printf '%s' "$pw" | oc create secret generic kaidan-load-auth -n "$NS" --from-file=password=/dev/stdin >/dev/null
}

show_url() {
    local host; host="$(oc get route "$APP" -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "$host" ] || { echo -e "${YELLOW}Route がありません${RESET}"; return 0; }
    echo -e "${GREEN}Gangi Performance Suite: https://${host} (ユーザー kaidan)${RESET}"
    echo "  パスワードをクリップボードへ: oc get secret kaidan-load-auth -n $NS -o jsonpath='{.data.password}' | base64 -d | pbcopy"
}

deploy() {
    [ -f "$SRC/deploy/openshift.yaml" ] || { echo -e "${RED}${SRC}/deploy/openshift.yaml が見つかりません (git clone https://github.com/nmushino/datamesh-gangiperformancesuite)${RESET}" >&2; exit 1; }
    local hosts tmp
    oc get project "$NS" &>/dev/null || oc new-project "$NS" >/dev/null
    hosts="$(allowed_hosts)"
    echo -e "${BLUE}# 負荷をかけてよいホスト: ${hosts}${RESET}"
    ensure_secret
    sed "s|^\( *KAIDAN_ALLOWED_HOSTS:\).*|\1 \"${hosts}\"|" "$SRC/deploy/openshift.yaml" | oc apply -n "$NS" -f - >/dev/null

    # Dockerfile をルートに置いた一時コピーから流す
    tmp="$(mktemp -d)"
    trap 'command rm -rf "$tmp"' EXIT
    cp -R "$SRC/pom.xml" "$SRC/src" "$tmp/"
    command cp -f "$SRC/deploy/Dockerfile" "$tmp/Dockerfile"
    echo -e "${BLUE}# 本体をビルドします${RESET}"
    oc start-build "$APP" -n "$NS" --from-dir="$tmp" --follow --wait
    echo -e "${BLUE}# 記録用ブラウザをビルドします (イメージが約 3GB あり、時間がかかります)${RESET}"
    oc start-build kaidan-recorder -n "$NS" --from-dir="$SRC/recorder" --follow --wait

    # ConfigMap だけが変わった場合も反映する
    oc rollout restart "deploy/$APP" -n "$NS" >/dev/null
    oc rollout status "deploy/$APP" -n "$NS" --timeout=600s
    show_url
}

cleanup() {
    oc get project "$NS" &>/dev/null || { echo "${NS} はありません"; return 0; }
    if [ "${GANGI_PURGE:-0}" = 1 ]; then oc delete project "$NS"; return 0; fi
    oc delete -n "$NS" --ignore-not-found route/"$APP" service/"$APP" deployment/"$APP" \
        buildconfig/"$APP" buildconfig/kaidan-recorder imagestream/"$APP" imagestream/kaidan-recorder
    echo -e "${YELLOW}レポートの PVC と Secret は残しています (GANGI_PURGE=1 で削除)${RESET}"
}

case "$1" in
    deploy)  deploy ;;
    status)  oc get deploy,pod,route -n "$NS"; show_url ;;
    cleanup) cleanup ;;
esac
