#!/bin/bash
# =============================================================================
# Script Name: refresh-api-egress.sh
# Description: A/B/C サイトの Kubernetes API サーバー (6443) の現在の IP を解決し、
#              DH の NetworkPolicy `ai-agent-api-egress` (6443 への egress 許可) を作成/更新する。
#
#              サンドボックスを作り直すと API サーバーの IP が変わる。ai-agent-policy には古い IP しか無く、
#              オーケストレーターから A/B/C の API (Managed トピック一覧など) へ届かなくなるため、
#              IP は git に書かず、この NetworkPolicy だけが持つ (許可は ai-agent-policy との和集合。
#              Argo CD の同期でも消えない)。refresh-kafka-egress.sh と同じ方式。
#
# Usage:
#   KUBECONFIG=<DH> ./script/refresh-api-egress.sh            # 作成/更新して反映
#   DRY_RUN=1 KUBECONFIG=<DH> ./script/refresh-api-egress.sh  # 差分だけ表示
#   HOSTS="api.a.example api.b.example" ...                   # ホスト名を直接指定するとき
#
# 必要: oc, python3, dig(または getent)。A/B/C の API のホストは、各サイトの kubeconfig
#       (SITE_KUBECONFIG_A/B/C。既定 .droneshop/kubeconfig-A/B/C) の server から読む。
# =============================================================================
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
NS="${AI_AGENT_NAMESPACE:-ai-agent-platform}"
NP="${API_EGRESS_POLICY:-ai-agent-api-egress}"
BASE_NP="${NETWORKPOLICY:-ai-agent-policy}"
export DR="${DRY_RUN:-0}"

hosts="${HOSTS:-}"
if [ -z "$hosts" ]; then
    for s in A B C; do
        kc_var="SITE_KUBECONFIG_$s"; kc="${!kc_var:-.droneshop/kubeconfig-$s}"
        h="$(KUBECONFIG="$kc" oc config view --minify -o jsonpath='{.clusters[0].cluster.server}' | sed -E 's#^https?://##; s#:[0-9]+$##')"
        hosts="$hosts $h"
    done
fi

ips=""
for h in $hosts; do
    r="$( (dig +short "$h" 2>/dev/null || getent hosts "$h" | awk '{print $1}') | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
    ips="$ips $r"
done
ips="$(echo $ips | tr ' ' '\n' | sort -u | grep -v '^$' | tr '\n' ' ')"
[ -n "$ips" ] || { echo "API サーバーの IP を解決できませんでした" >&2; exit 1; }
echo "解決した API サーバーの IP: $ips"

sel="$(oc -n "$NS" get networkpolicy "$BASE_NP" -o json | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["spec"]["podSelector"]))')"
old="$(oc -n "$NS" get networkpolicy "$NP" -o json 2>/dev/null | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
print(" ".join(sorted(t["ipBlock"]["cidr"] for e in d["spec"].get("egress",[]) for t in e.get("to",[]) if "ipBlock" in t)))' || true)"
IPS="$ips" OLD="$old" python3 - <<'PY'
import os
new={ip+"/32" for ip in os.environ["IPS"].split()}; old=set(os.environ["OLD"].split())
print("追加: ", sorted(new-old)); print("削除: ", sorted(old-new))
PY
[ "$DR" = 1 ] && exit 0

IPS="$ips" SEL="$sel" NSN="$NS" NPN="$NP" python3 - <<'PY' | oc apply -f -
import json, os
print(json.dumps({
    "apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
    "metadata": {"name": os.environ["NPN"], "namespace": os.environ["NSN"],
                 "labels": {"app.kubernetes.io/managed-by": "refresh-api-egress.sh"},
                 "annotations": {"note": "A/B/C の Kubernetes API (6443) への egress。IP は script/refresh-api-egress.sh が更新する。git には書かない"}},
    "spec": {"podSelector": json.loads(os.environ["SEL"]), "policyTypes": ["Egress"],
             "egress": [{"to": [{"ipBlock": {"cidr": ip + "/32"}} for ip in sorted(os.environ["IPS"].split())],
                         "ports": [{"port": 6443, "protocol": "TCP"}]}]}}))
PY
echo "NetworkPolicy ${NP} を反映しました"
