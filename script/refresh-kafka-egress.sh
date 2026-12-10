#!/bin/bash
# =============================================================================
# Script Name: refresh-kafka-egress.sh
# Description: A/B/C サイトの Kafka external リスナー(AWS ELB)の現在の IP を解決し、
#              DH の NetworkPolicy `ai-agent-kafka-egress` (9094 への egress 許可) を作成/更新する。
#
#              ELB の IP は再割り当てされるため、Chatbot の kafka_broker_topic_scan が
#              "Timed out waiting for a node assignment" で全サイト失敗したときに実行する。
#
#              GitOps 方針: IP は git (kustomize の ai-agent-policy) に書かない。
#              この NetworkPolicy だけが IP を持ち、本スクリプトが管理する (NetworkPolicy は
#              許可の和集合なので、ai-agent-policy と併用される)。
#              `oc apply -k` / Argo CD の同期で、IP が古い値に戻ることはない。
#
# Usage:
#   KUBECONFIG=<DH> ./script/refresh-kafka-egress.sh            # 作成/更新して反映
#   DRY_RUN=1 KUBECONFIG=<DH> ./script/refresh-kafka-egress.sh  # 差分だけ表示
#   HOSTS="a.elb.amazonaws.com b.elb.amazonaws.com" ...         # サイトの kubeconfig が無いとき、ホスト名を直接指定
#
# 必要: oc, python3, dig(または getent)。各サイトの kubeconfig は SITE_KUBECONFIG_A/B/C
#       (既定: .droneshop/kubeconfig-A/B/C)。HOSTS を指定すれば不要。
# =============================================================================
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
NS="${AI_AGENT_NAMESPACE:-ai-agent-platform}"
NP="${KAFKA_EGRESS_POLICY:-ai-agent-kafka-egress}"
BASE_NP="${NETWORKPOLICY:-ai-agent-policy}"      # podSelector を揃える元
export DR="${DRY_RUN:-0}"

hosts="${HOSTS:-}"
if [ -z "$hosts" ]; then
    for s in A B C; do
        kc_var="SITE_KUBECONFIG_$s"; kc="${!kc_var:-.droneshop/kubeconfig-$s}"
        h="$(KUBECONFIG="$kc" oc -n "${SITE_NAMESPACE:-quarkusdroneshop-demo}" get kafka shop-cluster -o json | python3 -c '
import json,sys
k=json.load(sys.stdin)
ext=[l for l in k["spec"]["kafka"]["listeners"] if l["name"]=="external"][0]
hs=[b["advertisedHost"] for b in ext.get("configuration",{}).get("brokers",[]) if b.get("advertisedHost")]
for l in k.get("status",{}).get("listeners",[]):
    if l.get("name")=="external": hs += [a["host"] for a in l.get("addresses",[]) if a.get("host")]
print(" ".join(hs))')"
        hosts="$hosts $h"
    done
fi

ips=""
for h in $hosts; do
    r="$( (dig +short "$h" 2>/dev/null || getent hosts "$h" | awk '{print $1}') | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
    ips="$ips $r"
done
ips="$(echo $ips | tr ' ' '\n' | sort -u | grep -v '^$' | tr '\n' ' ')"
[ -n "$ips" ] || { echo "ELB の IP を解決できませんでした" >&2; exit 1; }
echo "解決した ELB の IP: $ips"

# 既存 (あれば) との差分を表示し、NetworkPolicy を作る/更新する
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
                 "labels": {"app.kubernetes.io/managed-by": "refresh-kafka-egress.sh"},
                 "annotations": {"note": "A/B/C の Kafka (AWS ELB) への 9094 egress。IP は script/refresh-kafka-egress.sh が更新する。git には書かない"}},
    "spec": {"podSelector": json.loads(os.environ["SEL"]), "policyTypes": ["Egress"],
             "egress": [{"to": [{"ipBlock": {"cidr": ip + "/32"}} for ip in sorted(os.environ["IPS"].split())],
                         "ports": [{"port": 9094, "protocol": "TCP"}]}]}}))
PY
echo "NetworkPolicy ${NP} を反映しました"
