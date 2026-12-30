#!/bin/bash
# Argo CD (OpenShift GitOps) を用意する。
#
#   gitops.sh apply        DH: Operator を入れ、DH の Application (datamesh-console / ai-agent-dev) を登録する
#                          (droneshop.sh up の gitops ステージ)
#   gitops.sh setup        A・B・C: アプリを Argo CD で配備できる状態にする (droneshop.sh up の gitops-setup ステージ)
#                            1. Operator が入っているかを確かめる (入れるのは Ansible。droneshop.sh up の operators ステージ)
#                            2. アプリの Namespace に、argocd.argoproj.io/managed-by=openshift-gitops を付ける
#                            3. 品質ゲート用の RBAC (Role quality-gate-release) を作る
#                            4. Argo CD の画面に admin で入ったとき、Application が見えるようにする
#                               (CR の spec.rbac に g, admin, role:admin を足す。ensure_argocd_admin)
#                          アプリの Application は、ocpdeploy.sh pipeline deploy が、Pipeline の適用の前に作る。
#   gitops.sh setup-down   A・B・C: GITOPS_APPS のアプリの Application を消す (Operator は残す)
#
# 既にあるものは、変更しない (Operator も Application も、無いときだけ作る)。
#
#   環境変数:
#     DEMO_NS=quarkusdroneshop-demo      アプリの Namespace
#     RBAC_FILE=<path>                   品質ゲート用 RBAC (既定: アプリのリポジトリの argocd/rbac.yaml。8 つとも同じ内容)
#     GITOPS_APPS="web counter ..."      setup-down で消すアプリ
#     ARGOCD_ADMIN_USER=admin            Argo CD の管理者にする OpenShift のユーザー名 (画面に OpenShift で入るユーザー)
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKSPACE="${WORKSPACE_DIR:-$(cd "$REPO_ROOT/.." && pwd)}"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
DEMO_NS="${DEMO_NS:-quarkusdroneshop-demo}"
GITOPS_NS="openshift-gitops"
ARGOCD_CR="openshift-gitops"
ARGOCD_ADMIN_USER="${ARGOCD_ADMIN_USER:-admin}"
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
    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    echo -e "${RED}ERROR: OpenShift GitOps Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=<A|B|C|DH>)${RESET}" >&2
    return 1
}

# Argo CD の画面に OpenShift (dex) で入ったユーザーが、Application を見られるようにする。
# 権限は、OpenShift のグループ (cluster-admins) か、ユーザー名で決まる。既定の権限は空のため、
# グループに入っていないユーザー (例: C の admin。グループが無い) は、ログインできても何も見えない。
# 既にあるものは変えない。Operator の標準の権限 (cluster-admins) は、残す。
ensure_argocd_admin() {
    local i policy scopes line="g, ${ARGOCD_ADMIN_USER}, role:admin"
    local tries="${ARGOCD_WAIT_TRIES:-24}"
    for i in $(seq 1 "$tries"); do
        oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" >/dev/null 2>&1 && break
        [ "$i" -lt "$tries" ] && sleep 5
    done
    if ! oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" >/dev/null 2>&1; then
        echo -e "${YELLOW}  ⚠ Argo CD (CR $ARGOCD_CR) がまだありません。管理者の権限は、後で gitops.sh setup を再実行してください${RESET}"
        return 0
    fi
    policy="$(oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" -o jsonpath='{.spec.rbac.policy}' 2>/dev/null || true)"
    scopes="$(oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" -o jsonpath='{.spec.rbac.scopes}' 2>/dev/null || true)"
    if printf '%s\n' "$policy" | grep -qxF -- "$line" && printf '%s' "$scopes" | grep -q 'email'; then
        echo -e "${GREEN}  → Argo CD の管理者 ($ARGOCD_ADMIN_USER) は設定済みです${RESET}"
        return 0
    fi
    local patch
    patch="$(printf '%s' "$policy" | LINE="$line" python3 -I -c '
import sys,json,os
p=sys.stdin.read()
if not p.strip():
    # spec.rbac.policy を設定すると、Operator の標準の権限が使われなくなる。標準の 2 行を残す
    p="g, system:cluster-admins, role:admin\ng, cluster-admins, role:admin\n"
lines=[l for l in p.split("\n") if l.strip()]
if os.environ["LINE"] not in lines:
    lines.append(os.environ["LINE"])
print(json.dumps({"spec":{"rbac":{"policy":"\n".join(lines)+"\n","scopes":"[groups, email]"}}}))')" || return 1
    oc patch argocd "$ARGOCD_CR" -n "$GITOPS_NS" --type=merge -p "$patch" >/dev/null || return 1
    echo -e "${GREEN}  → Argo CD の管理者に $ARGOCD_ADMIN_USER を足しました (画面は、入り直すと見えます)${RESET}"
}

# managed-by を付けた Namespace に、GitOps の Operator が権限を作るまで待つ。上限を超えたら、警告して進む
wait_argocd_rbac() { # <namespace>
    local limit="${ARGOCD_RBAC_WAIT:-60}" waited=0
    until oc auth can-i patch imagestreams.image.openshift.io -n "$1" \
            --as="system:serviceaccount:$GITOPS_NS:$ARGOCD_CR-argocd-application-controller" >/dev/null 2>&1; do
        if [ "$waited" -ge "$limit" ]; then
            echo -e "${YELLOW}  ⚠ $1 の Argo CD の権限が、${limit} 秒たっても確認できません。そのまま進みます${RESET}"; return 0
        fi
        sleep 3; waited=$((waited+3))
    done
}

apply() {
    install_operator || return 1
    ensure_argocd_admin || return 1
    local f name
    # Console の Namespace の権限は、Application の登録より先に用意する (後にすると、最初の比較が権限不足で失敗する)
    if oc get ns datamesh-console >/dev/null 2>&1; then
        oc label ns datamesh-console "argocd.argoproj.io/managed-by=$GITOPS_NS" --overwrite >/dev/null || return 1
        echo -e "${GREEN}  → datamesh-console に managed-by=$GITOPS_NS を付けました${RESET}"
        wait_argocd_rbac datamesh-console
    fi
    for f in "${APPS[@]}"; do
        if [ ! -f "$f" ]; then echo -e "${YELLOW}  ⚠ $f がありません。スキップ (WORKSPACE_DIR=$WORKSPACE)${RESET}"; continue; fi
        name="$(awk '/^  name:/{print $2; exit}' "$f")"
        if oc get application.argoproj.io "$name" -n "$GITOPS_NS" >/dev/null 2>&1; then
            echo -e "${GREEN}  → Application $name は既にあります (変更しません)${RESET}"
        else
            # 1 クラスタ構成は、AI Agent の Application が single の overlay を見る
            local overlay=dev; [ "${TOPOLOGY:-multi}" != single ] || overlay=single
            sed "s|overlays/dev$|overlays/$overlay|" "$f" | oc apply -f - >/dev/null && echo -e "${GREEN}  → Application $name を登録しました${RESET}"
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
    ensure_argocd_admin || return 1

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
