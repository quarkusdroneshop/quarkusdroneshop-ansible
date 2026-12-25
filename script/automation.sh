#!/usr/bin/env bash
# Console の受け入れ検査、データプロダクトのリリース (Pipeline / Argo CD Application)、AI Agent の watcher を入れる。
# 定義を適用し、各サイトのリリース Pipeline を検査だけで 1 回起動する。プロダクトの Application の Sync は、人が行う。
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

# リリース Pipeline を、検査だけ (AUTO_RELEASE=false が既定) で 1 回起動し、結果を待つ。
# 他の PipelineRun が実行中の間と、DiskPressure のときは、重ねて起動しない。RUN_PIPELINE=0 で省略
run_release() { # <a|b|c>
    local i running pr st
    [ "${RUN_PIPELINE:-1}" = 1 ] || return 0
    wait_sa
    for i in $(seq 1 "${RUN_WAIT_TRIES:-80}"); do
        running="$(oc get pipelinerun -n "$NS" --no-headers 2>/dev/null | awk '$2=="Unknown"' | wc -l | tr -d ' ')"
        [ "$running" = 0 ] && break
        [ "$i" = 1 ] && echo "  実行中の PipelineRun が終わるのを待っています..."
        sleep "${RUN_WAIT_INTERVAL:-30}"
    done
    [ "$running" = 0 ] || { warn "実行中の PipelineRun があるため、リリース Pipeline は起動しません"; return 1; }
    if oc get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="DiskPressure")].status}{"\n"}{end}' | grep -q True; then
        warn "ノードが DiskPressure のため、リリース Pipeline は起動しません"; return 1
    fi
    local manifest
    manifest="$(sed "s/value: asite}/value: ${1}site}/" "$DP/pipeline/pipelinerun.yaml")"
    case "$manifest" in *"value: ${1}site}"*) ;; *) warn "pipelinerun.yaml の SITE を置き換えられないため、起動しません"; return 1 ;; esac
    pr="$(printf '%s\n' "$manifest" | oc create -f - -o name)" || return 1
    echo "  $pr を起動しました (SITE=${1}site、検査のみ)"
    for i in $(seq 1 "${RUN_WAIT_TRIES:-80}"); do
        st="$(oc get "$pr" -n "$NS" -o jsonpath='{.status.conditions[0].status}')"
        case "$st" in True) echo "  成功しました"; return 0 ;; False) warn "失敗しました: $pr"; return 1 ;; esac
        sleep "${RUN_WAIT_INTERVAL:-30}"
    done
    warn "時間内に終わりませんでした: $pr"; return 1
}

SCRIPT_DIR_AUTOMATION="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
site() {
    local letter="$1" f lower
    lower="$(printf '%s' "$letter" | tr 'A-C' 'a-c')"
    [ -d "$DP/pipeline" ] || { warn "$DP がありません。スキップします"; return 0; }
    # git-clone と publish-test-report は、アプリの CI/CD (cicd ステージ) が入れた Task を使う
    oc apply -k "$DP/pipeline"
    if ! oc get crd applications.argoproj.io >/dev/null 2>&1; then
        warn "Argo CD がないため、Application は作りません (gitops-setup ステージが先に必要です)"
        run_release "$lower"
        return
    fi
    oc apply -f "$DP/release/argocd/application-common.yaml"
    for f in "$DP"/dataproduct/*/deploy/argocd/application-"${lower}"site.yaml; do
        if [ -f "$f" ]; then oc apply -f "$f"; fi
    done
    # Sync の前に、書き込み先の Iceberg テーブルをそろえる (空のサイトは、バックアップから戻す)。失敗しても up は止めない
    if [ "${SYNC_DATAPRODUCTS:-1}" = 1 ]; then
        "$SCRIPT_DIR_AUTOMATION/dataproducts-seed.sh" "$letter" || warn "テーブルをそろえられませんでした"
    fi
    # 品質ゲート (検査の Pipeline) が通ったときだけ Sync する。失敗しても up は止めない
    if run_release "$lower" && [ "${RUN_PIPELINE:-1}" = 1 ] && [ "${SYNC_DATAPRODUCTS:-1}" = 1 ]; then
        "$SCRIPT_DIR_AUTOMATION/dataproducts-sync.sh" "$letter" \
            || warn "データプロダクトの Sync が終わっていません。データを戻す前なら、restore のあとで自動で実行します"
    fi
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
