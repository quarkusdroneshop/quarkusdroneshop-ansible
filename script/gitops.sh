#!/bin/bash
# Argo CD (OpenShift GitOps) を用意する。
#
#   gitops.sh apply        DH: Operator を入れ、DH の Application (datamesh-console / ai-agent-dev) を登録する
#                          (droneshop.sh up の gitops ステージ)
#   gitops.sh setup        A・B・C: アプリを Argo CD で配備できる状態にする (droneshop.sh up の gitops-setup ステージ)
#                            1. Operator を入れる (無いときだけ)
#                            2. アプリの Namespace に、argocd.argoproj.io/managed-by=openshift-gitops を付ける
#                            3. 品質ゲート用の RBAC (Role quality-gate-release) を作る
#                          アプリの Application は、ocpdeploy.sh pipeline deploy が、Pipeline の適用の前に作る。
#   gitops.sh setup-down   A・B・C: GITOPS_APPS のアプリの Application を消す (Operator は残す)
#
# 既にあるものは、変更しない (Operator も Application も、無いときだけ作る)。
#
#   環境変数:
#     DEMO_NS=quarkusdroneshop-demo      アプリの Namespace
#     RBAC_FILE=<path>                   品質ゲート用 RBAC (既定: アプリのリポジトリの argocd/rbac.yaml。8 つとも同じ内容)
#     GITOPS_APPS="web counter ..."      setup-down で消すアプリ
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKSPACE="${WORKSPACE_DIR:-$(cd "$REPO_ROOT/.." && pwd)}"
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; RED='\033[0;31m'; RESET='\033[0m'
DEMO_NS="${DEMO_NS:-quarkusdroneshop-demo}"
GITOPS_NS="openshift-gitops"
OPERATOR_MANIFEST="$REPO_ROOT/openshift/openshift-gitops.yaml"
APPS=(
  "$WORKSPACE/datamesh-console/deploy/argocd/datamesh-console.yaml"
  "$WORKSPACE/datamesh-ai-agent-platform/deployment/argocd/apps/ai-agent-dev.yaml"
)

# アプリ名 -> リポジトリ (ocpdeploy.sh の _pipeline_manifest と同じ対応)
app_repo() {
    case "$1" in
        homeofficebackend) echo "quarkusdroneshop-homeoffice" ;;
        *)                 echo "quarkusdroneshop-$1" ;;
    esac
}

install_operator() {
    if oc get crd applications.argoproj.io >/dev/null 2>&1; then
        echo -e "${GREEN}  → Argo CD は導入済みです${RESET}"
        return 0
    fi
    [ -f "$OPERATOR_MANIFEST" ] || { echo -e "${RED}ERROR: $OPERATOR_MANIFEST がありません${RESET}" >&2; return 1; }
    echo -e "${BLUE}[GitOps] OpenShift GitOps Operator を導入します${RESET}"
    oc apply -f "$OPERATOR_MANIFEST" >/dev/null || return 1
    local i
    for i in $(seq 1 60); do oc get crd applications.argoproj.io >/dev/null 2>&1 && break; sleep 10; done
    oc get crd applications.argoproj.io >/dev/null 2>&1 || { echo -e "${RED}ERROR: Argo CD の CRD が現れませんでした${RESET}" >&2; return 1; }
    for i in $(seq 1 60); do oc get ns "$GITOPS_NS" >/dev/null 2>&1 && break; sleep 5; done
    oc rollout status deploy/openshift-gitops-server -n "$GITOPS_NS" --timeout=300s >/dev/null 2>&1 || true
}

apply() {
    install_operator || return 1
    local f name
    for f in "${APPS[@]}"; do
        if [ ! -f "$f" ]; then echo -e "${YELLOW}  ⚠ $f がありません。スキップ (WORKSPACE_DIR=$WORKSPACE)${RESET}"; continue; fi
        name="$(awk '/^  name:/{print $2; exit}' "$f")"
        if oc get application.argoproj.io "$name" -n "$GITOPS_NS" >/dev/null 2>&1; then
            echo -e "${GREEN}  → Application $name は既にあります (変更しません)${RESET}"
        else
            oc apply -f "$f" >/dev/null && echo -e "${GREEN}  → Application $name を登録しました${RESET}"
        fi
    done
}

# 品質ゲート用の RBAC。8 つのアプリのリポジトリに、同じ内容がある。最初に見つかったものを使う
find_rbac() {
    local f
    if [ -n "${RBAC_FILE:-}" ]; then echo "$RBAC_FILE"; return; fi
    for f in "$WORKSPACE"/quarkusdroneshop-web/argocd/rbac.yaml "$WORKSPACE"/quarkusdroneshop-*/argocd/rbac.yaml; do
        [ -f "$f" ] && { echo "$f"; return; }
    done
}

setup() {
    install_operator || return 1

    # Namespace に、Argo CD が配備してよいことを示す。付くと、Argo CD が、その Namespace に Role を作る
    if ! oc get ns "$DEMO_NS" >/dev/null 2>&1; then
        echo -e "${RED}ERROR: Namespace $DEMO_NS がありません (platform ステージが先に必要です)${RESET}" >&2
        return 1
    fi
    if [ "$(oc get ns "$DEMO_NS" -o jsonpath='{.metadata.labels.argocd\.argoproj\.io/managed-by}' 2>/dev/null)" = "$GITOPS_NS" ]; then
        echo -e "${GREEN}  → $DEMO_NS のラベルは設定済みです${RESET}"
    else
        oc label ns "$DEMO_NS" "argocd.argoproj.io/managed-by=$GITOPS_NS" --overwrite >/dev/null || return 1
        echo -e "${GREEN}  → $DEMO_NS に managed-by=$GITOPS_NS を付けました${RESET}"
    fi
    local i
    for i in $(seq 1 12); do
        oc get role openshift-gitops-argocd-application-controller -n "$DEMO_NS" >/dev/null 2>&1 && break
        sleep 5
    done
    oc get role openshift-gitops-argocd-application-controller -n "$DEMO_NS" >/dev/null 2>&1 \
        || echo -e "${YELLOW}  ⚠ Argo CD の Role が $DEMO_NS にまだありません。少し待ってから Sync してください${RESET}"

    # 品質ゲート: Pipeline の ServiceAccount が、Application を更新・Sync できるようにする
    local rbac; rbac="$(find_rbac)"
    if [ -z "$rbac" ] || [ ! -f "$rbac" ]; then
        echo -e "${YELLOW}  ⚠ 品質ゲート用の RBAC (argocd/rbac.yaml) が見つかりません。スキップ (WORKSPACE_DIR=$WORKSPACE)${RESET}"
        return 0
    fi
    oc apply -f "$rbac" >/dev/null || return 1
    echo -e "${GREEN}  → 品質ゲート用の RBAC を適用しました ($(basename "$(dirname "$(dirname "$rbac")")"))${RESET}"
}

setup_down() {
    oc get crd applications.argoproj.io >/dev/null 2>&1 || { echo -e "${GREEN}  → Argo CD が無いため、何もしません${RESET}"; return 0; }
    local app repo f name
    for app in ${GITOPS_APPS:-}; do
        repo="$(app_repo "$app")"
        f="$WORKSPACE/$repo/argocd/application.yaml"
        [ -f "$f" ] || continue
        name="$(awk '/^  name:/{print $2; exit}' "$f")"
        if oc get application.argoproj.io "$name" -n "$GITOPS_NS" >/dev/null 2>&1; then
            oc delete application.argoproj.io "$name" -n "$GITOPS_NS" --wait=false >/dev/null 2>&1 \
                && echo -e "${GREEN}  → Application $name を削除しました${RESET}"
        fi
    done
}

case "${1:-apply}" in
    apply)      apply ;;
    setup)      setup ;;
    setup-down) setup_down ;;
    *) echo "使い方: $0 {apply|setup|setup-down}" >&2; exit 2 ;;
esac
