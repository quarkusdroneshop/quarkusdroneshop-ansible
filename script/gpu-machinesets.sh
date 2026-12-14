#!/bin/bash
# Qwen4 用の GPU の MachineSet を、インスタンスの種類ごとに作る (台数 0 で作る。起動は ensure Job が行い、期限で 0 に戻す)。
#
# 容量不足 (InsufficientInstanceCapacity) のときに、別の種類・別のゾーンへ回れるよう、既存の GPU MachineSet
# (g6e.12xlarge) を複製して、-g6e24 (g6e.24xlarge) と -p4d (p4d.24xlarge) を作る。GPU 1 枚の MachineSet
# (-gpu、g6e.2xlarge) は、不要と決めたので、複製もしないし、動かさない。
#
# 使用方法: KUBECONFIG=<DH> ./script/gpu-machinesets.sh [apply|list]
#   apply : 無ければ作る (有れば何もしない)
#   list  : 一覧を出す
set -euo pipefail
NS=openshift-machine-api
# 複製元 (g6e.12xlarge)。AZ ごと。PVC (EBS) が AZ 固定なので、AZ は変えない。
BASES="${GPU_BASE_MACHINESETS:-ocp-bxfrr-gpu-us-east-2a ocp-bxfrr-gpu-us-east-2b ocp-bxfrr-gpu-us-east-2c-g6e}"
# 接尾辞:インスタンスの種類
VARIANTS="${GPU_VARIANTS:--g6e24:g6e.24xlarge -p4d:p4d.24xlarge}"

command -v oc >/dev/null || { echo "oc が必要です"; exit 1; }

case "${1:-list}" in
list)
    oc get machineset -n "$NS" -o custom-columns=NAME:.metadata.name,TYPE:.spec.template.spec.providerSpec.value.instanceType,DESIRED:.spec.replicas,READY:.status.readyReplicas 2>/dev/null | grep -E "NAME|gpu" || true
    ;;
apply)
    for base in $BASES; do
        for v in $VARIANTS; do
            suffix="${v%%:*}"; itype="${v##*:}"
            new="$(echo "$base" | sed 's/-g6e$//')${suffix}"
            if oc get machineset "$new" -n "$NS" >/dev/null 2>&1; then echo "  あります: $new"; continue; fi
            oc get machineset "$base" -n "$NS" -o json | NEW="$new" ITYPE="$itype" python3 -c '
import json, os, sys
m = json.load(sys.stdin); new = os.environ["NEW"]
m["metadata"] = {"name": new, "namespace": "openshift-machine-api", "labels": m["metadata"].get("labels", {})}
m["spec"]["replicas"] = 0
key = "machine.openshift.io/cluster-api-machineset"
m["spec"]["selector"]["matchLabels"][key] = new
m["spec"]["template"]["metadata"]["labels"][key] = new
m["spec"]["template"]["spec"]["providerSpec"]["value"]["instanceType"] = os.environ["ITYPE"]
m.pop("status", None)
print(json.dumps(m))' | oc create -f - >/dev/null
            echo "  作成: $new ($itype、台数 0)"
        done
    done
    echo "権限 (Role) と確保先の並びは、./script/aiagent-watcher.sh deploy が、orchestrator の GPU_TARGETS から作る。"
    ;;
*) echo "使用方法: $0 [apply|list]"; exit 1 ;;
esac
