#!/bin/bash
# A/B/C サイトの変更を定期的に調べて Datamesh Console に送る CronJob (watcher) を、DH クラスタの ai-agent-platform にデプロイする。
#
#   ./script/aiagent-watcher.sh deploy     CronJob / RBAC を作成・更新 (イメージと環境変数は ai-agent-orchestrator から複製)
#   ./script/aiagent-watcher.sh run        今すぐ 1 回実行 (Job を作ってログを表示)
#   ./script/aiagent-watcher.sh status     CronJob と直近の Job
#   ./script/aiagent-watcher.sh cleanup    CronJob / RBAC を削除
#
# 環境変数:
#   WATCH_SCHEDULE   cron 式 (既定 */15 * * * *)
#   WATCHER_USE_LLM  1 で、AI の補助が要る提案があるときだけ GPU (vLLM) を起動して使い、終わったら 0 に戻す (既定 0)
#   VLLM_NAMESPACE / VLLM_DEPLOYMENT   既定 ai-model-serving / vllm-qwen4-35b-a3b
set -euo pipefail

NS="${AI_AGENT_NAMESPACE:-ai-agent-platform}"
MODEL_NS="${VLLM_NAMESPACE:-ai-model-serving}"
MODEL_DEPLOY="${VLLM_DEPLOYMENT:-vllm-qwen4-35b-a3b}"
SCHEDULE="${WATCH_SCHEDULE:-*/15 * * * *}"
USE_LLM="${WATCHER_USE_LLM:-0}"
NAME="datamesh-watcher"

case "${1:-}" in deploy|run|status|cleanup) ;; *) echo "使用方法: $0 {deploy|run|status|cleanup}"; exit 1 ;; esac
command -v oc >/dev/null || { echo "oc が必要です"; exit 1; }

deploy() {
    oc get deploy ai-agent-orchestrator -n "$NS" >/dev/null || { echo "ai-agent-orchestrator が見つかりません"; exit 1; }
    local sa
    sa="$(oc get deploy ai-agent-orchestrator -n "$NS" -o jsonpath='{.spec.template.spec.serviceAccountName}')"
    sa="${sa:-default}"

    # GPU (vLLM) を 0 ⇄ 1 にするための最小権限 (対象 Deployment だけ)
    if oc get ns "$MODEL_NS" >/dev/null 2>&1; then
        oc apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: ${NAME}-gpu, namespace: ${MODEL_NS}}
rules:
- {apiGroups: [apps], resources: [deployments], resourceNames: [${MODEL_DEPLOY}], verbs: [get, patch]}
- {apiGroups: [apps], resources: [deployments/scale], resourceNames: [${MODEL_DEPLOY}], verbs: [get, patch, update]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: ${NAME}-gpu, namespace: ${MODEL_NS}}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${NAME}-gpu}
subjects: [{kind: ServiceAccount, name: ${sa}, namespace: ${NS}}]
EOF
    fi

    # GPU ノード (MachineSet) を増減するための最小権限。GPU_MACHINESETS (カンマ区切り) を指定したときだけ付与する。
    # モデルの PVC は EBS で AZ 固定のため、PVC と同じ AZ の MachineSet だけを指定すること。
    # 対象は、GPU_MACHINESETS と、orchestrator の GPU_TARGETS (MachineSet:Deployment の並び) に出てくる MachineSet の和集合。
    local targets_ms
    targets_ms="$(oc get deploy ai-agent-orchestrator -n "$NS" -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
env = {e["name"]: e.get("value", "") for e in d["spec"]["template"]["spec"]["containers"][0].get("env", [])}
print(",".join(p.split(":")[0].strip() for p in env.get("GPU_TARGETS", "").split(",") if p.strip()))')"
    GPU_MACHINESETS="$(printf '%s,%s' "${GPU_MACHINESETS:-}" "$targets_ms" | tr ',' '\n' | sed '/^ *$/d' | awk '!seen[$0]++' | paste -sd, -)"
    if [ -n "${GPU_MACHINESETS:-}" ]; then
        local ms_names
        ms_names="$(echo "$GPU_MACHINESETS" | tr -d ' ' | sed 's/[^,][^,]*/"&"/g; s/,/, /g')"
        oc apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: ${NAME}-node, namespace: openshift-machine-api}
rules:
- {apiGroups: [machine.openshift.io], resources: [machinesets], resourceNames: [${ms_names}], verbs: [get, patch]}
- {apiGroups: [machine.openshift.io], resources: [machinesets/scale], resourceNames: [${ms_names}], verbs: [get, patch, update]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: ${NAME}-node, namespace: openshift-machine-api}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${NAME}-node}
subjects: [{kind: ServiceAccount, name: ${sa}, namespace: ${NS}}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: ${NAME}-nodes-read}
rules:
- {apiGroups: [""], resources: [nodes], verbs: [get, list]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: ${NAME}-nodes-read}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: ${NAME}-nodes-read}
subjects: [{kind: ServiceAccount, name: ${sa}, namespace: ${NS}}]
EOF
    fi

    # イメージと環境変数 (サイトの接続情報・Console のトークン) は orchestrator と同じものを使う
    oc get deploy ai-agent-orchestrator -n "$NS" -o json | NAME="$NAME" NS="$NS" SCHEDULE="$SCHEDULE" USE_LLM="$USE_LLM" MODEL_NS="$MODEL_NS" MODEL_DEPLOY="$MODEL_DEPLOY" GPU_MACHINESETS="${GPU_MACHINESETS:-}" python3 -c '
import json, os, sys
d = json.load(sys.stdin)
c = d["spec"]["template"]["spec"]["containers"][0]
# NOTE: orchestrator の VLLM_BASE_URL / VLLM_MODEL / VLLM_API_KEY は、Chat 用 LLM (qwen3 等) の接続先なので引き継がない。
# watcher は解析用の大型モデル (VLLM_DEPLOYMENT) の Service を既定の URL で使う。
env = [e for e in c.get("env", []) if e["name"].startswith(("ASITE_K8S", "BSITE_K8S", "CSITE_K8S", "DATAMESH_CONSOLE")) or e["name"] in ("ASITE_NAMESPACE", "BSITE_NAMESPACE", "CSITE_NAMESPACE")]
env += [{"name": "WATCHER_USE_LLM", "value": os.environ["USE_LLM"]},
        {"name": "VLLM_NAMESPACE", "value": os.environ["MODEL_NS"]},
        {"name": "VLLM_DEPLOYMENT", "value": os.environ["MODEL_DEPLOY"]},
        {"name": "GPU_MACHINESETS", "value": os.environ.get("GPU_MACHINESETS", "")}]
# 確保先 (MachineSet:Deployment を、先頭から試す順) と、再試行の設定は、orchestrator と同じ値にする (ensure Job が使う)
env += [e for e in c.get("env", []) if e["name"] in ("GPU_TARGETS", "ENSURE_HOURS", "ENSURE_MAX_HOURS", "ENSURE_RETRY_MINUTES", "ENSURE_MAX_ATTEMPTS")]
seen, out = set(), []
for e in reversed(env):
    if e["name"] not in seen:
        seen.add(e["name"]); out.append(e)
cj = {
  "apiVersion": "batch/v1", "kind": "CronJob",
  "metadata": {"name": os.environ["NAME"], "namespace": os.environ["NS"]},
  "spec": {
    "schedule": os.environ["SCHEDULE"], "concurrencyPolicy": "Forbid",
    "successfulJobsHistoryLimit": 2, "failedJobsHistoryLimit": 3,
    "jobTemplate": {"spec": {"backoffLimit": 0, "activeDeadlineSeconds": 3600, "template": {"metadata": {"labels": {"app": "datamesh-watcher"}}, "spec": {
      "restartPolicy": "Never",
      "serviceAccountName": d["spec"]["template"]["spec"].get("serviceAccountName", "default"),
      "containers": [{
        "name": "watcher", "image": c["image"], "imagePullPolicy": "Always",
        "command": ["python", "-m", "agent.watcher.watcher"],
        "env": out,
        "resources": {"requests": {"cpu": "50m", "memory": "128Mi"}, "limits": {"memory": "256Mi"}},
      }]}}}},
  },
}
print(json.dumps(cj))' | oc apply -f -
    echo "CronJob ${NAME} を作成しました (schedule: ${SCHEDULE}, LLM: ${USE_LLM})"
}

run() {
    oc delete job "${NAME}-manual" -n "$NS" --ignore-not-found >/dev/null
    oc create job "${NAME}-manual" --from=cronjob/"$NAME" -n "$NS" >/dev/null
    oc wait --for=condition=complete --for=condition=failed job/"${NAME}-manual" -n "$NS" --timeout=1800s >/dev/null 2>&1 || true
    oc logs job/"${NAME}-manual" -n "$NS" --tail=50
}

status() {
    oc get cronjob "$NAME" -n "$NS"
    oc get job -n "$NS" --no-headers 2>/dev/null | grep "$NAME" | tail -3 || true
}

cleanup() {
    oc delete cronjob "$NAME" -n "$NS" --ignore-not-found
    oc delete role,rolebinding "${NAME}-gpu" -n "$MODEL_NS" --ignore-not-found
}

"${1}"
