#!/usr/bin/env bash
# Console の受け入れ検査、データプロダクトのリリース (Pipeline / Argo CD Application)、AI Agent の watcher を入れる。
# 定義を適用するだけで、PipelineRun の起動と、プロダクトの Application の Sync は、人が行う。
#   ./script/automation.sh site A|B|C   データプロダクトの Pipeline と Argo CD Application (KUBECONFIG はそのサイト)
#   ./script/automation.sh hub          受け入れ検査の Pipeline と、watcher の CronJob (KUBECONFIG は DH)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DP="${DATAPRODUCTS_DIR:-$ROOT/datamesh-dataproducts}"
CONSOLE="${DATAMESH_CONSOLE_DIR:-$ROOT/datamesh-console}"
TEKTON="${TEKTON_DIR:-$ROOT/tekton-pipelines}"
NS=quarkusdroneshop-cicd

warn() { echo "  ⚠ $*" >&2; }

wait_sa() {
    local i
    for i in $(seq 1 "${PIPELINE_SA_TRIES:-60}"); do
        oc get serviceaccount pipeline -n "$NS" >/dev/null 2>&1 && return 0
        sleep "${PIPELINE_SA_INTERVAL:-5}"
    done
    warn "$NS に ServiceAccount pipeline がありません。OpenShift Pipelines Operator を確認してください"
    return 1
}

site() {
    local letter="$1" f lower
    lower="$(printf '%s' "$letter" | tr 'A-C' 'a-c')"
    [ -d "$DP/pipeline" ] || { warn "$DP がありません。スキップします"; return 0; }
    # git-clone と publish-test-report は、アプリの CI/CD (cicd ステージ) が入れた Task を使う
    oc apply -k "$DP/pipeline"
    if ! oc get crd applications.argoproj.io >/dev/null 2>&1; then
        warn "Argo CD がないため、Application は作りません (gitops-setup ステージが先に必要です)"
        return 0
    fi
    oc apply -f "$DP/release/argocd/application-common.yaml"
    for f in "$DP"/dataproduct/*/deploy/argocd/application-"${lower}"site.yaml; do
        if [ -f "$f" ]; then oc apply -f "$f"; fi
    done
}

hub() {
    if [ -d "$DP/pipeline" ] && [ -f "$TEKTON/common-functions/tasks/git-clone.yaml" ]; then
        oc create namespace "$NS" --dry-run=client -o yaml | oc apply -f -
        wait_sa
        oc apply -n "$NS" -f "$TEKTON/common-functions/tasks/git-clone.yaml"
        oc apply -f "$DP/pipeline/onboarding-pipeline.yaml" -n "$NS"
        oc apply -f "$CONSOLE/deploy/cicd/pipeline-access.yaml"
    else
        warn "datamesh-dataproducts か tekton-pipelines がありません。受け入れ検査はスキップします"
    fi
    if oc get deployment ai-agent-orchestrator -n ai-agent-platform >/dev/null 2>&1; then
        "$SCRIPT_DIR/aiagent-watcher.sh" deploy
    else
        warn "ai-agent-orchestrator がないため、watcher はスキップします (aiagent ステージの後に再実行してください)"
    fi
}

case "${1:-}" in
    site) case "${2:-}" in A|B|C) site "$2" ;; *) echo "使用方法: $0 site A|B|C" >&2; exit 1 ;; esac ;;
    hub)  hub ;;
    *)    echo "使用方法: $0 {site A|B|C|hub}" >&2; exit 1 ;;
esac
