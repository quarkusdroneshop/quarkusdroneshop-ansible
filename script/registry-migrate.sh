#!/usr/bin/env bash
# Apicurio Registry 2.x のスキーマを 3.x に移し、接続先 (Service と Ingress の名前・ホスト) を 3.x に向ける。
#   KUBECONFIG=<対象クラスタ> ./script/registry-migrate.sh           何をするかの表示だけ
#   KUBECONFIG=<対象クラスタ> ./script/registry-migrate.sh --apply   実行
# 切り替えの間、レジストリは短く止まる。2.x の保存データ (トピック kafkasql-journal) は残す。
# 戻すときは、ここで作った Service と Ingress を消し、退避した apicurioregistry.yaml を適用する。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NS="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
OLD=droneshop-apicurioregistry-kafkasql
BACKUP="${BACKUP_DIR:-$ROOT/.droneshop/registry-backup-$(date +%Y%m%d-%H%M%S)}"

oc get apicurioregistry "$OLD" -n "$NS" >/dev/null 2>&1 || { echo "2.x はありません。何もしません ($NS)"; exit 0; }
HOST="$(oc get ingress "$OLD-ingress" -n "$NS" -o jsonpath='{.spec.rules[0].host}')"
DOMAIN="${HOST#"$OLD.$NS.router-default."}"
echo "接続先: $(oc whoami --show-server)  namespace: $NS"
echo "2.x ($HOST) のスキーマを 3.x に移し、2.x の定義を削除します。退避先: $BACKUP"
[ "${1:-}" = --apply ] || { echo "実行するには --apply を付けます"; exit 0; }
[ "${ASSUME_YES:-}" = 1 ] || { read -rp "実行しますか？(yes/no): " a; [ "$a" = yes ] || { echo "中止しました"; exit 1; }; }

render() { sed -e "s/{{ project_namespace }}/$NS/g" -e "s/{{ registry_channel }}/$CHANNEL/g" -e "s/{{ apps_domain }}/$DOMAIN/g" "$ROOT/templates/$1"; }
CHANNEL="$(awk '/^registry_channel:/ {print $2}' "$ROOT/defaults/main.yml")"

mkdir -p "$BACKUP"
oc get apicurioregistry "$OLD" -n "$NS" -o yaml | sed -e '/^  uid:/d' -e '/^  resourceVersion:/d' -e '/^status:/,$d' > "$BACKUP/apicurioregistry.yaml"

render apicurio-registry-sub.yaml.j2 | oc apply -f -
for _ in $(seq 1 60); do oc get crd apicurioregistries3.registry.apicur.io >/dev/null 2>&1 && break; sleep 10; done
for _ in $(seq 1 20); do render apicurio-registry.yaml.j2 | oc apply -f - && break; sleep 15; done
for _ in $(seq 1 30); do oc get deployment droneshop-registry3-app-deployment -n "$NS" >/dev/null 2>&1 && break; sleep 10; done
oc rollout status deployment/droneshop-registry3-app-deployment -n "$NS" --timeout=600s

PORT="${LOCAL_PORT:-18200}"
oc port-forward -n "$NS" svc/droneshop-registry3-app-service "$PORT:8080" >/dev/null 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null || true' EXIT
sleep 5

# ID の一覧 (版ごとの globalId と contentId)。書き込まれたメッセージは ID でスキーマを指すので、一致が必要
ids() {
    python3 - "$1" <<'PY'
import json, sys, urllib.request
base = sys.argv[1] + "/apis/registry/v2"
def get(path): return json.load(urllib.request.urlopen(base + path, timeout=30))
for a in get("/search/artifacts?limit=500")["artifacts"]:
    group = a.get("groupId") or "default"
    for v in get(f"/groups/{group}/artifacts/{a['id']}/versions?limit=500")["versions"]:
        print(group, a["id"], v["version"], v["globalId"], v["contentId"])
PY
}

curl -sfS -m 120 -o "$BACKUP/export.zip" "http://$HOST/apis/registry/v2/admin/export"
ids "http://$HOST" | sort > "$BACKUP/ids-2.txt"
if [ -z "$(ids "http://localhost:$PORT")" ]; then
    curl -sfS -m 300 -H 'Content-Type: application/zip' --data-binary "@$BACKUP/export.zip" \
        "http://localhost:$PORT/apis/registry/v3/admin/import"
    sleep 10
fi
ids "http://localhost:$PORT" | sort > "$BACKUP/ids-3.txt"
diff "$BACKUP/ids-2.txt" "$BACKUP/ids-3.txt" || { echo "ID が一致しません。2.x はそのままにして中止します" >&2; exit 1; }
echo "ID 一致: $(wc -l < "$BACKUP/ids-3.txt" | tr -d ' ') 版"

oc delete apicurioregistry "$OLD" -n "$NS" --wait=true --timeout=180s
for _ in $(seq 1 30); do oc get ingress "$OLD-ingress" -n "$NS" >/dev/null 2>&1 || break; sleep 4; done
render apicurio-registry-expose.yaml.j2 | oc apply -f -
for _ in $(seq 1 30); do curl -sf -m 10 -o /dev/null "http://$HOST/apis/ccompat/v7/subjects" && break; sleep 4; done
curl -sfS -m 10 -o /dev/null "http://$HOST/apis/ccompat/v7/subjects"
echo "切り替えました。スキーマを使うアプリを再起動してください (例: oc rollout restart deployment/counter deployment/web -n $NS)"
