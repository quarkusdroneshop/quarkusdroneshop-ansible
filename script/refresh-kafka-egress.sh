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
#   Kafka 以外 (例: A/B/C のレジストリの Route、HTTP の 80) も、同じ仕組みで許可できる:
#     KAFKA_EGRESS_POLICY=ai-agent-registry-egress EGRESS_PORT=80 CRON_NAME=registry-egress-refresh \
#     HOSTS="<Route のホスト名 ...>" INSTALL_CRON=1 KUBECONFIG=<DH> ./script/refresh-kafka-egress.sh
#   INSTALL_CRON=1 KUBECONFIG=<DH> ./script/refresh-kafka-egress.sh
#                                                               # 反映に加えて、定期更新の CronJob (kafka-egress-refresh、毎時) を入れる。
#                                                               # ELB のホスト名は ConfigMap に持つので、CronJob は各サイトの kubeconfig が要らない。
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
PORT="${EGRESS_PORT:-9094}"      # 許可するポート (Kafka: 9094。レジストリの Route (HTTP): 80)

hosts="${HOSTS:-}"
if [ -z "$hosts" ]; then
    for s in A B C; do
        kc_var="SITE_KUBECONFIG_$s"; kc="${!kc_var:-.droneshop/kubeconfig-$s}"
        h="$(KUBECONFIG="$kc" oc -n "${SITE_NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}" get kafka shop-cluster -o json | python3 -c '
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

IPS="$ips" SEL="$sel" NSN="$NS" NPN="$NP" PORT="$PORT" python3 - <<'PY' | oc apply -f -
import json, os
print(json.dumps({
    "apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
    "metadata": {"name": os.environ["NPN"], "namespace": os.environ["NSN"],
                 "labels": {"app.kubernetes.io/managed-by": "refresh-kafka-egress.sh"},
                 "annotations": {"note": "A/B/C への egress (Kafka の 9094 など。ポートは EGRESS_PORT)。IP は script/refresh-kafka-egress.sh が更新する。git には書かない"}},
    "spec": {"podSelector": json.loads(os.environ["SEL"]), "policyTypes": ["Egress"],
             "egress": [{"to": [{"ipBlock": {"cidr": ip + "/32"}} for ip in sorted(os.environ["IPS"].split())],
                         "ports": [{"port": int(os.environ["PORT"]), "protocol": "TCP"}]}]}}))
PY
echo "NetworkPolicy ${NP} を反映しました"

# ---- 定期更新 (CronJob) ----
# ELB の IP は、数日で変わる。ホスト名 (Kafka の advertisedHost) は変わらないので、DH の中で、DNS を解決し直して、
# NetworkPolicy の IP を更新する。ホスト名は ConfigMap に持つ。
if [ "${INSTALL_CRON:-0}" = 1 ]; then
    CJ_NAME="${CRON_NAME:-kafka-egress-refresh}"
    IMAGE="$(oc -n "$NS" get deploy ai-agent-orchestrator -o jsonpath='{.spec.template.spec.containers[0].image}')"
    HOSTS_LIST="$(echo $hosts | tr ' ' '\n' | sort -u | grep -v '^$' | tr '\n' ' ')"
    HOSTS_LIST="$HOSTS_LIST" CJ_NAME="$CJ_NAME" EGRESS_PORT="$PORT" NSN="$NS" NPN="$NP" IMAGE="$IMAGE" SCHEDULE="${CRON_SCHEDULE:-17 * * * *}" python3 - <<'PY' | oc apply -f -
import json, os
ns, name, np_ = os.environ["NSN"], os.environ["CJ_NAME"], os.environ["NPN"]
SCRIPT = r'''import json, os, socket, ssl, sys, urllib.request
SA = "/var/run/secrets/kubernetes.io/serviceaccount/"
ns, np_ = open(SA + "namespace").read().strip(), os.environ["POLICY"]
hosts = open("/config/hosts").read().split()
ips, bad = set(), []
for h in hosts:
    try:
        ips |= {r[4][0] for r in socket.getaddrinfo(h, int(os.environ["PORT"]), socket.AF_INET, socket.SOCK_STREAM)}
    except OSError as e:
        bad.append("%s (%s)" % (h, e))
if bad or not ips:
    # 一部でも解決できないときは更新しない (DNS の一時的な失敗で、許可する IP を、減らさないため)
    print("解決できないホストがあるため、更新しません:", bad); sys.exit(1)
url = "https://kubernetes.default.svc/apis/networking.k8s.io/v1/namespaces/%s/networkpolicies/%s" % (ns, np_)
ctx = ssl.create_default_context(cafile=SA + "ca.crt")
tok = open(SA + "token").read().strip()
def call(method, body=None, ctype="application/json"):
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + tok, "Content-Type": ctype})
    return json.load(urllib.request.urlopen(req, context=ctx, timeout=20))
cur = call("GET")
old = {t["ipBlock"]["cidr"] for e in cur["spec"].get("egress", []) for t in e.get("to", []) if "ipBlock" in t}
new = {ip + "/32" for ip in ips}
print("追加:", sorted(new - old)); print("削除:", sorted(old - new))
if new != old:
    call("PATCH", {"spec": {"egress": [{"to": [{"ipBlock": {"cidr": c}} for c in sorted(new)], "ports": [{"port": int(os.environ["PORT"]), "protocol": "TCP"}]}]}},
         "application/merge-patch+json")
    print("NetworkPolicy を更新しました")
'''
objs = [
 {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": name, "namespace": ns},
  "data": {"hosts": "\n".join(os.environ["HOSTS_LIST"].split()) + "\n", "refresh.py": SCRIPT}},
 {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": name, "namespace": ns}},
 {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": name, "namespace": ns},
  "rules": [{"apiGroups": ["networking.k8s.io"], "resources": ["networkpolicies"], "resourceNames": [np_], "verbs": ["get", "patch"]}]},
 {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": name, "namespace": ns},
  "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": name},
  "subjects": [{"kind": "ServiceAccount", "name": name, "namespace": ns}]},
 {"apiVersion": "batch/v1", "kind": "CronJob", "metadata": {"name": name, "namespace": ns},
  "spec": {"schedule": os.environ["SCHEDULE"], "concurrencyPolicy": "Forbid", "successfulJobsHistoryLimit": 1, "failedJobsHistoryLimit": 2,
           "jobTemplate": {"spec": {"backoffLimit": 1, "activeDeadlineSeconds": 300, "template": {"metadata": {"labels": {"app": name}}, "spec": {
             "restartPolicy": "Never", "serviceAccountName": name,
             "containers": [{"name": "refresh", "image": os.environ["IMAGE"], "imagePullPolicy": "IfNotPresent",
                             "command": ["python", "/config/refresh.py"], "env": [{"name": "POLICY", "value": np_}, {"name": "PORT", "value": os.environ["EGRESS_PORT"]}],
                             "volumeMounts": [{"name": "config", "mountPath": "/config", "readOnly": True}],
                             "resources": {"requests": {"cpu": "20m", "memory": "64Mi"}, "limits": {"memory": "128Mi"}}}],
             "volumes": [{"name": "config", "configMap": {"name": name}}]}}}}}},
]
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": objs}))
PY
    echo "CronJob ${CJ_NAME} (schedule: ${CRON_SCHEDULE:-17 * * * *}) を入れました"
fi
