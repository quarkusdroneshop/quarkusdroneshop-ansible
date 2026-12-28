#!/usr/bin/env bash
# Developer Hub の Topology/Kubernetes タブは、カタログの
#   backstage.io/kubernetes-label-selector: app.kubernetes.io/instance=quarkusdroneshop-<app>
# でデプロイを探す。パイプラインが作る Deployment には app=<name> しか付かないため、
# 現在の oc コンテキストのクラスタで、存在するものにだけ instance ラベルを足す (冪等)。
#   使い方: KUBECONFIG=<サイトの kubeconfig> ./script/fix-instance-labels.sh
set -uo pipefail
NS="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
# Deployment 名:カタログのコンポーネント名の末尾
MAP="counter:counter web:web inventory:inventory qdca10:qdca10 qdca10pro:qdca10pro homeoffice-backend:homeoffice homeoffice-ui:homeoffice-ui homecustomer-ui:homecustomer-ui"
for pair in $MAP; do
  d="${pair%%:*}"; v="quarkusdroneshop-${pair##*:}"
  oc -n "$NS" get deploy "$d" >/dev/null 2>&1 || continue
  cur=$(oc -n "$NS" get deploy "$d" -o jsonpath='{.spec.template.metadata.labels.app\.kubernetes\.io/instance}')
  [ "$cur" = "$v" ] && { echo "ok   $d"; continue; }
  oc -n "$NS" patch deploy "$d" --type merge -p \
    "{\"metadata\":{\"labels\":{\"app.kubernetes.io/instance\":\"$v\"}},\"spec\":{\"template\":{\"metadata\":{\"labels\":{\"app.kubernetes.io/instance\":\"$v\"}}}}}" \
    && echo "set  $d -> $v"
done
