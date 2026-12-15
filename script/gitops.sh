#!/bin/bash
# Argo CD (OpenShift GitOps) を用意し、DH の Application (datamesh-console / ai-agent-dev) を登録する。
#   使い方: gitops.sh apply   (droneshop.sh up の gitops ステージから呼ばれる)
# 既にあるものは、変更しない (Operator も Application も、無いときだけ作る)。
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKSPACE="${WORKSPACE_DIR:-$(cd "$REPO_ROOT/.." && pwd)}"
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; RED='\033[0;31m'; RESET='\033[0m'
APPS=(
  "$WORKSPACE/datamesh-console/deploy/argocd/datamesh-console.yaml"
  "$WORKSPACE/datamesh-ai-agent-platform/deployment/argocd/apps/ai-agent-dev.yaml"
)

apply() {
    if ! oc get crd applications.argoproj.io >/dev/null 2>&1; then
        echo -e "${BLUE}[GitOps] OpenShift GitOps Operator を導入します${RESET}"
        oc apply -f - <<'YAML' >/dev/null
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata: {name: openshift-gitops-operator, namespace: openshift-operators}
spec:
  channel: latest
  name: openshift-gitops-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
YAML
        local i
        for i in $(seq 1 60); do oc get crd applications.argoproj.io >/dev/null 2>&1 && break; sleep 10; done
        oc get crd applications.argoproj.io >/dev/null 2>&1 || { echo -e "${RED}ERROR: Argo CD の CRD が現れませんでした${RESET}" >&2; return 1; }
        for i in $(seq 1 60); do oc get ns openshift-gitops >/dev/null 2>&1 && break; sleep 5; done
        oc rollout status deploy/openshift-gitops-server -n openshift-gitops --timeout=300s >/dev/null 2>&1 || true
    else
        echo -e "${GREEN}  → Argo CD は導入済みです${RESET}"
    fi
    local f name
    for f in "${APPS[@]}"; do
        if [ ! -f "$f" ]; then echo -e "${YELLOW}  ⚠ $f がありません。スキップ (WORKSPACE_DIR=$WORKSPACE)${RESET}"; continue; fi
        name="$(awk '/^  name:/{print $2; exit}' "$f")"
        if oc get application.argoproj.io "$name" -n openshift-gitops >/dev/null 2>&1; then
            echo -e "${GREEN}  → Application $name は既にあります (変更しません)${RESET}"
        else
            oc apply -f "$f" >/dev/null && echo -e "${GREEN}  → Application $name を登録しました${RESET}"
        fi
    done
}

case "${1:-apply}" in
    apply) apply ;;
    *) echo "使い方: $0 apply" >&2; exit 2 ;;
esac
