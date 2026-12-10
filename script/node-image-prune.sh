#!/bin/bash
set -euo pipefail
# =============================================================================
# Script Name: node-image-prune.sh
# Description: 単一ノードの DH で、ディスク圧迫 (DiskPressure) の原因になる
#              「どのコンテナからも使われていない、内部レジストリ由来の古いイメージ」を
#              ノードから削除する。再ビルド (orchestrator 等は 1 回 約1.2GiB) のたびに
#              古いダイジェストが残り、/var が 85% を超えると DiskPressure になるため。
#
#              安全のため:
#                - 既定は一覧表示のみ (APPLY=1 で削除)
#                - 対象は image-registry.openshift-image-registry.svc 由来で、かつ
#                  コンテナ (停止中も含む) が参照していないイメージだけ
#                - `crictl rmi --prune` のような一括削除はしない
#                - 削除したイメージは必要になれば内部レジストリから再取得される
#
# Usage:
#   KUBECONFIG=.droneshop/kubeconfig-DH ./script/node-image-prune.sh           # 一覧のみ
#   KUBECONFIG=.droneshop/kubeconfig-DH APPLY=1 ./script/node-image-prune.sh   # 削除
#
#   NODE=<ノード名>   対象ノード (既定: 先頭のノード)
#   THRESHOLD=80      使用率 (%) がこれ未満なら何もしない (APPLY=1 のとき。既定 0 = 常に実行)
#   TOLERATE=1        ノードが disk-pressure の taint を持ち、`oc debug` の Pod が動かないときに使う。
#                     taint を許容する一時 Pod (一時 Namespace) を作って実行し、終わったら削除する
#
# Prerequisites:
#   - oc がログイン済みで、`oc debug node` (特権 Pod) を実行できること
# =============================================================================

command -v oc &>/dev/null || { echo "エラー: oc が必要です" >&2; exit 1; }
oc whoami &>/dev/null || { echo "エラー: oc login が必要です" >&2; exit 1; }
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cluster-guard.sh"; cluster_guard

NODE="${NODE:-$(oc get nodes -o name | head -1)}"
NODE="${NODE#node/}"
THRESHOLD="${THRESHOLD:-0}"
APPLY="${APPLY:-0}"
REG_PREFIX="image-registry.openshift-image-registry.svc"

TOLERATE="${TOLERATE:-0}"
WORK="$(mktemp -d)"
TMP_NS=""
cleanup() { rm -rf "$WORK"; [ -z "$TMP_NS" ] || oc delete ns "$TMP_NS" --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

# ノード上でコマンドを実行する。TOLERATE=1 のときは、taint を許容する一時 Pod を使う
nrun() {
  if [ "$TOLERATE" != 1 ]; then
    oc debug "node/${NODE}" --quiet -- chroot /host bash -c "$1"; return
  fi
  if [ -z "$TMP_NS" ]; then
    TMP_NS="prune-$(date +%s)"
    oc create ns "$TMP_NS" >/dev/null
    oc label ns "$TMP_NS" pod-security.kubernetes.io/enforce=privileged security.openshift.io/scc.podSecurityLabelSync=false --overwrite >/dev/null
    cat <<EOF | oc -n "$TMP_NS" create -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: prune}
spec:
  nodeName: ${NODE}
  hostPID: true
  restartPolicy: Never
  tolerations: [{operator: Exists}]
  containers:
    - name: c
      image: registry.access.redhat.com/ubi9/ubi-minimal
      command: [sleep, "900"]
      securityContext: {privileged: true, runAsUser: 0}
      volumeMounts: [{name: host, mountPath: /host}]
  volumes: [{name: host, hostPath: {path: /}}]
EOF
    oc -n "$TMP_NS" wait --for=condition=Ready pod/prune --timeout=240s >/dev/null
  fi
  oc -n "$TMP_NS" exec prune -- chroot /host bash -c "$1"
}

echo "ノード: ${NODE}"
nrun 'df -h /var | tail -1; echo "@@@"; crictl images -o json; echo "@@@"; crictl ps -a -o json' > "$WORK/out" 2>/dev/null

head -1 "$WORK/out" | awk '{print "ディスク: /var " $5 " 使用 (空き " $4 ")"}'
USED_PCT="$(head -1 "$WORK/out" | awk '{gsub("%","",$5); print $5}')"
if [ "$APPLY" = 1 ] && [ "$USED_PCT" -lt "$THRESHOLD" ]; then
  echo "使用率 ${USED_PCT}% は THRESHOLD=${THRESHOLD}% 未満のため何もしません"; exit 0
fi

python3 - "$WORK/out" "$REG_PREFIX" > "$WORK/ids" <<'PY'
import json, sys
raw = open(sys.argv[1]).read().split("@@@")
imgs = json.loads(raw[1][raw[1].index("{"):])["images"]
cs = json.loads(raw[2][raw[2].index("{"):])["containers"]
prefix = sys.argv[2]
used = {c["imageRef"] for c in cs} | {c.get("image", {}).get("image", "") for c in cs}
total = 0
for i in imgs:
    names = (i.get("repoTags") or []) + (i.get("repoDigests") or [])
    if i["id"] in used or any(n in used for n in names):
        continue
    if names and all(n.startswith(prefix) for n in names):
        print(i["id"])
        total += int(i.get("size", 0))
sys.stderr.write("削除対象: 見かけ上 %.1f GiB (レイヤーは共有しているため、実際の回収量はこれより小さい)\n" % (total / 2**30))
PY
COUNT="$(wc -l < "$WORK/ids" | tr -d ' ')"
echo "削除対象イメージ: ${COUNT} 個"
if [ "$APPLY" != 1 ]; then
  echo "(一覧のみ。削除するには APPLY=1 を付けて再実行してください)"; exit 0
fi
[ "$COUNT" -gt 0 ] || { echo "削除するイメージはありません"; exit 0; }

IDS="$(tr '\n' ' ' < "$WORK/ids")"
nrun "for i in ${IDS}; do crictl rmi \$i 2>&1 | tail -1; done | cut -c1-120; echo; df -h /var | tail -1" 2>/dev/null \
  | tail -n +1
