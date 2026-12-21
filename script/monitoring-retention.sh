#!/bin/bash
set -euo pipefail
# =============================================================================
# Script Name: monitoring-retention.sh
# Description: クラスタの Prometheus (openshift-monitoring) の保持期間とサイズ上限を絞る。
#              OpenShift の既定は、保持 15 日・サイズ上限なし・保存先は emptyDir (ノードのディスク)。
#              単一ノードのサンドボックスでは、これが 11GiB 以上になり、DiskPressure の原因になった。
#
#              安全のため:
#                - 既存の cluster-monitoring-config がある場合は、他の設定を残して、
#                  prometheusK8s の retention / retentionSize だけを書き換える (全体を上書きしない)
#                - すでに同じ値なら、何もしない (冪等)
#                - 既存の設定を PyYAML で読めないときは、変更せずに止まる
#                - Pod が作り直され、emptyDir のメトリクス履歴は消える
#
# Usage:
#   KUBECONFIG=.droneshop/kubeconfig-DH ./script/monitoring-retention.sh
#
#   RETENTION=3d        保持期間 (既定 3d)
#   RETENTION_SIZE=5GB  サイズ上限 (既定 5GB)
#   WAIT=1              Prometheus が反映されて Ready になるまで待つ (既定 1)
#
# Prerequisites:
#   - oc がログイン済みで、openshift-monitoring の ConfigMap を編集できること (cluster-admin)
# =============================================================================

command -v oc &>/dev/null || { echo "エラー: oc が必要です" >&2; exit 1; }
oc whoami &>/dev/null || { echo "エラー: oc login が必要です" >&2; exit 1; }
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cluster-guard.sh"; cluster_guard

NS=openshift-monitoring
CM=cluster-monitoring-config
RETENTION="${RETENTION:-3d}"
RETENTION_SIZE="${RETENTION_SIZE:-5GB}"
WAIT="${WAIT:-1}"
[[ "$RETENTION" =~ ^[0-9]+[smhdwy]$ ]] || { echo "エラー: RETENTION の形式が不正です: $RETENTION (例: 3d)" >&2; exit 1; }
[[ "$RETENTION_SIZE" =~ ^[0-9]+(KB|MB|GB|TB)$ ]] || { echo "エラー: RETENTION_SIZE の形式が不正です: $RETENTION_SIZE (例: 5GB)" >&2; exit 1; }

oc get ns "$NS" &>/dev/null || { echo "エラー: namespace $NS がありません (OpenShift のモニタリングが無効?)" >&2; exit 1; }

current="$(oc get prometheus k8s -n "$NS" -o jsonpath='{.spec.retention} {.spec.retentionSize}' 2>/dev/null || true)"
if [ "$current" = "$RETENTION $RETENTION_SIZE" ]; then
  echo "Prometheus の保持はすでに ${RETENTION} / ${RETENTION_SIZE} です。何もしません。"; exit 0
fi
echo "現在: ${current:-不明} → 設定: ${RETENTION} ${RETENTION_SIZE}"

if oc get cm "$CM" -n "$NS" &>/dev/null; then
  python3 -c 'import yaml' 2>/dev/null || { echo "エラー: $CM が既にあり、マージには PyYAML が必要です (pip install pyyaml)。変更していません。" >&2; exit 1; }
  new="$(oc get cm "$CM" -n "$NS" -o jsonpath='{.data.config\.yaml}' | RETENTION="$RETENTION" RETENTION_SIZE="$RETENTION_SIZE" python3 -c '
import os, sys, yaml
d = yaml.safe_load(sys.stdin.read() or "") or {}
if not isinstance(d, dict):
    sys.exit("config.yaml がマッピングではありません")
p = d.setdefault("prometheusK8s", {}) or {}
p["retention"] = os.environ["RETENTION"]
p["retentionSize"] = os.environ["RETENTION_SIZE"]
d["prometheusK8s"] = p
print(yaml.safe_dump(d, default_flow_style=False, allow_unicode=True), end="")
')"
  oc create cm "$CM" -n "$NS" --from-literal="config.yaml=$new" --dry-run=client -o yaml | oc apply -f - >/dev/null
  echo "既存の $CM に、retention / retentionSize を反映しました (他の設定は残しています)。"
else
  cat <<YAML | oc apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${CM}
  namespace: ${NS}
data:
  config.yaml: |
    prometheusK8s:
      retention: ${RETENTION}
      retentionSize: ${RETENTION_SIZE}
YAML
  echo "$CM を作成しました。"
fi

if [ "$WAIT" = 1 ]; then
  for _ in $(seq 1 36); do
    [ "$(oc get prometheus k8s -n "$NS" -o jsonpath='{.spec.retention} {.spec.retentionSize}' 2>/dev/null)" = "$RETENTION $RETENTION_SIZE" ] && break
    sleep 5
  done
  oc rollout status statefulset/prometheus-k8s -n "$NS" --timeout=300s || echo "警告: Prometheus の起動を待ちきれませんでした (反映は進行中の可能性があります)" >&2
  echo "反映後: $(oc get prometheus k8s -n "$NS" -o jsonpath='{.spec.retention} {.spec.retentionSize}')"
fi
