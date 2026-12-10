#!/bin/bash
# =============================================================================
# Script Name: gpu-setup.sh
# Description: GPU 環境のセットアップ (OpenShift on AWS)。
#   1. Node Feature Discovery (NFD) Operator とインスタンスを作成
#   2. NVIDIA GPU Operator と ClusterPolicy を作成
#   3. GPU 用 MachineSet を作成して GPU ワーカーを追加 (課金が発生する)
#   4. ノードが Ready になり nvidia.com/gpu が認識されるまで待機
#
# Usage:
#   ./script/gpu-setup.sh operators   - Operator のみ (GPU ノードは作らない)
#   ./script/gpu-setup.sh node        - GPU ノードの MachineSet を作成/スケール
#   ./script/gpu-setup.sh all         - 上記すべて
#   ./script/gpu-setup.sh status      - 状態確認
#   ./script/gpu-setup.sh cleanup     - GPU MachineSet を 0 台にする (Operator は残す)
#
# 環境変数: GPU_INSTANCE_TYPES (空白区切り, 既定 g6e.2xlarge g6e.xlarge g6e.4xlarge = L40S 48GB) / GPU_WAIT_MINUTES (空き待ちの分数。既定 8。超えたら次の AZ) / GPU_REPLICAS (既定 1) / GPU_EXPECTED (既定 1)
#   容量不足の場合は タイプ x AZ を順に試す
# =============================================================================
set -euo pipefail

GPU_REPLICAS="${GPU_REPLICAS:-1}"
MAPI_NS="openshift-machine-api"
RED="\033[31m"; GREEN="\033[32m"; BLUE="\033[34m"; YELLOW="\033[33m"; RESET="\033[0m"

case "${1:-}" in operators|node|all|status|cleanup) ;; *) echo "使用方法: $0 {operators|node|all|status|cleanup}"; exit 1 ;; esac
oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }

# 指定 namespace に OperatorGroup + Subscription を作り、CSV が Succeeded になるまで待つ。
install_operator() { # ns pkg catalog-source [all-namespaces]
    local ns="$1" pkg="$2" src="$3" allns="${4:-}" channel
    channel="$(oc get packagemanifest "$pkg" -n openshift-marketplace -o jsonpath='{.status.defaultChannel}')"
    echo -e "${BLUE}Operator ${pkg} (channel: ${channel}) を ${ns} にインストール${RESET}"
    oc get ns "$ns" &>/dev/null || oc create ns "$ns" >/dev/null
    if [ -z "$(oc get operatorgroup -n "$ns" -o name 2>/dev/null)" ]; then
        if [ -n "$allns" ]; then
            printf 'apiVersion: operators.coreos.com/v1\nkind: OperatorGroup\nmetadata: {name: %s}\nspec: {}\n' "$pkg" | oc apply -n "$ns" -f -
        else
            printf 'apiVersion: operators.coreos.com/v1\nkind: OperatorGroup\nmetadata: {name: %s}\nspec: {targetNamespaces: [%s]}\n' "$pkg" "$ns" | oc apply -n "$ns" -f -
        fi
    fi
    oc apply -n "$ns" -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata: {name: ${pkg}}
spec: {channel: "${channel}", name: ${pkg}, source: ${src}, sourceNamespace: openshift-marketplace, installPlanApproval: Automatic}
EOF
    local i=0 csv=""
    until [ -n "$csv" ] && [ "$(oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Succeeded" ]; do
        csv="$(oc get subscription "$pkg" -n "$ns" -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)"
        [ "$i" -ge 90 ] && { echo -e "${RED}${pkg} の CSV が Succeeded になりません${RESET}" >&2; return 1; }
        sleep 10; i=$((i+1))
    done
    echo -e "${GREEN}  → ${csv} Succeeded${RESET}"
}

# CSV の alm-examples から指定 Kind の例を取り出して apply する (CR の既定値に追従するため)
apply_example() { # ns csv-prefix kind
    local ns="$1" prefix="$2" kind="$3" csv
    csv="$(oc get csv -n "$ns" -o name | grep "$prefix" | head -1 | sed 's|.*/||')"
    oc get csv "$csv" -n "$ns" -o jsonpath='{.metadata.annotations.alm-examples}' \
      | python3 -c "
import json,sys
for e in json.load(sys.stdin):
    if e['kind']=='$kind':
        e['metadata'].pop('namespace',None); print(json.dumps(e)); break" \
      | oc apply -n "$ns" -f -
}

operators() {
    install_operator openshift-nfd nfd redhat-operators
    apply_example openshift-nfd nfd NodeFeatureDiscovery
    install_operator nvidia-gpu-operator gpu-operator-certified certified-operators
    apply_example nvidia-gpu-operator gpu-operator-certified ClusterPolicy
    echo -e "${GREEN}NFD / NVIDIA GPU Operator を用意しました${RESET}"
}

_gpu_count() {
    oc get nodes -o json | python3 -c 'import json,sys
print(sum(int(n["status"].get("allocatable",{}).get("nvidia.com/gpu","0")) for n in json.load(sys.stdin)["items"]))'
}

# 複製元 MachineSet から GPU MachineSet を作る (instanceType 差し替え / replicas 設定)
_apply_gpu_ms() { # src name instance-type
    oc get machineset "$1" -n "$MAPI_NS" -o json | python3 -c "
import json,sys
d=json.load(sys.stdin)
n='$2'
d['metadata']={'name':n,'namespace':'$MAPI_NS','labels':d['metadata'].get('labels',{})}
d.pop('status',None)
s=d['spec']; s['replicas']=int('$GPU_REPLICAS')
s['selector']['matchLabels']['machine.openshift.io/cluster-api-machineset']=n
t=s['template']
t['metadata']['labels']['machine.openshift.io/cluster-api-machineset']=n
t['spec'].setdefault('metadata',{}).setdefault('labels',{})['node-role.kubernetes.io/gpu']=''
t['spec']['metadata']['labels']['nvidia.com/gpu.workload']='true'
t['spec']['providerSpec']['value']['instanceType']='$3'
print(json.dumps(d))" | oc apply -f - >/dev/null
}

# 回復できない失敗 (Failed / vCPU クォータ超過 / 未対応) なら 0。容量不足 (InsufficientInstanceCapacity) は AWS が再試行するので含めない。
_gpu_machine_failed() { # machineset-name
    oc get machine -n "$MAPI_NS" -l "machine.openshift.io/cluster-api-machineset=$1" -o json 2>/dev/null | python3 -c '
import json,sys
for m in json.load(sys.stdin)["items"]:
    st=m.get("status",{})
    msgs=[c.get("message","") for c in st.get("providerStatus",{}).get("conditions",[])]
    if st.get("phase")=="Failed" or any("VcpuLimitExceeded" in x or "Unsupported" in x for x in msgs):
        sys.exit(0)
sys.exit(1)'
}

# インスタンスがまだ作られていない (providerID が無い) なら 0。容量待ちの判定に使う。
_gpu_not_launched() { # machineset-name
    oc get machine -n "$MAPI_NS" -l "machine.openshift.io/cluster-api-machineset=$1" -o json 2>/dev/null | python3 -c '
import json,sys
ms=json.load(sys.stdin)["items"]
sys.exit(0 if ms and not any(m.get("spec",{}).get("providerID") for m in ms) else 1)'
}

# 容量不足に備え、インスタンスタイプ x AZ (既存 worker MachineSet の AZ) を順に試す。
# GPU_INSTANCE_TYPES: 空白区切り (既定: L40S 48GB 単体。Qwen3-32B-FP8 が 1 枚に載る)
node() {
    local types="${GPU_INSTANCE_TYPES:-${GPU_INSTANCE_TYPE:-g6e.2xlarge g6e.xlarge g6e.4xlarge}}"
    local expected="${GPU_EXPECTED:-1}" t src name gpus i
    gpus="$(_gpu_count)"
    if [ "$gpus" -ge "$expected" ]; then echo -e "${GREEN}GPU は既に ${gpus} 枚あります${RESET}"; return 0; fi
    for t in $types; do
        for src in $(oc get machineset -n "$MAPI_NS" -o name | sed 's|.*/||' | grep -v -- '-gpu'); do
            name="${src/worker/gpu}"; [ "$name" != "$src" ] || name="${src}-gpu"
            echo -e "${BLUE}MachineSet ${src} を複製して ${name} (${t} x${GPU_REPLICAS}) を作成${RESET}"
            _apply_gpu_ms "$src" "$name" "$t"
            i=0
            while [ "$i" -lt 150 ]; do
                gpus="$(_gpu_count)"; [ "$gpus" -ge "$expected" ] && break
                if _gpu_machine_failed "$name"; then echo -e "${YELLOW}  失敗: ${name} (${t})。次の候補を試します${RESET}"; break; fi
                if _gpu_not_launched "$name" && [ "$i" -ge $(( ${GPU_WAIT_MINUTES:-8} * 6 )) ]; then
                    echo -e "${YELLOW}  ${GPU_WAIT_MINUTES:-8} 分待っても空きがありません: ${name} (${t})。次の AZ を試します${RESET}"; break
                fi
                if [ $((i % 6)) -eq 0 ]; then oc get machine -n "$MAPI_NS" -l "machine.openshift.io/cluster-api-machineset=${name}" --no-headers 2>/dev/null | awk '{print "  machine: "$1" "$2}' || true; fi
                sleep 10; i=$((i+1))
            done
            if [ "$gpus" -ge "$expected" ]; then echo -e "${GREEN}GPU を ${gpus} 枚認識しました (${t} / ${name})${RESET}"; return 0; fi
            oc scale machineset "$name" -n "$MAPI_NS" --replicas=0 >/dev/null 2>&1 || true
        done
    done
    echo -e "${RED}どの候補でも GPU を確保できませんでした (types: ${types})${RESET}" >&2; return 1
}

status() {
    echo "== Operators"; oc get csv -n openshift-nfd 2>/dev/null | grep -i nfd || true; oc get csv -n nvidia-gpu-operator 2>/dev/null | grep -i gpu-operator || true
    echo "== ClusterPolicy"; oc get clusterpolicy -o custom-columns=NAME:.metadata.name,STATE:.status.state 2>/dev/null || true
    echo "== Machines"; oc get machine -n "$MAPI_NS" 2>/dev/null
    echo "== Nodes (GPU)"; oc get nodes -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu'
}

cleanup() {
    local ms; ms="$(oc get machineset -n "$MAPI_NS" -o name | grep -- '-gpu' || true)"
    [ -n "$ms" ] || { echo "GPU MachineSet はありません"; return 0; }
    for m in $ms; do oc scale "$m" -n "$MAPI_NS" --replicas=0; done
    echo -e "${GREEN}GPU MachineSet を 0 台にしました (課金停止)${RESET}"
}

case "$1" in
    operators) operators ;;
    node)      node ;;
    all)       operators; node ;;
    status)    status ;;
    cleanup)   cleanup ;;
esac
