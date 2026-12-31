#!/bin/bash
# =============================================================================
# Script Name: yata.sh
# Description: Yata Security Insight (datamesh-yatasecurityinsight/) を OpenShift にデプロイする。
#   イメージは quay.io/nmushino/yata から取得し (ここではビルドしない)、deploy/helm/yata を
#   helm template で展開して適用する。Postgres は同じ namespace に1つ作る (検証用。冗長化とバックアップはない)。
#   このイメージには Trivy とコンテナの実行環境がないので、イメージの部品の検査と画面の診断は動かない。
#
# Usage:
#   ./script/yata.sh deploy    - (再) デプロイ
#   ./script/yata.sh status    - 状態と URL を表示
#   ./script/yata.sh cleanup   - 削除 (データベースの PVC と Secret は残す。YATA_PURGE=1 で namespace ごと削除)
#
# 環境変数 (任意):
#   YATA_DIR      ソースの場所 (既定: ../datamesh-yatasecurityinsight)
#   YATA_VERSION  イメージのタグ (既定: latest。無ければ quay.io で最後に公開されたタグ)
#   YATA_IMAGE    イメージの置き場所 (既定: quay.io/nmushino/yata)
#   YATA_REALM    ログインに使う Keycloak の realm (既定: rhdh)
#   KEYCLOAK_NAMESPACE / KEYCLOAK_ADMIN / KEYCLOAK_ADMIN_PASSWORD  (既定: keycloak / Secret keycloak-initial-admin)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC="${YATA_DIR:-$REPO_ROOT/../datamesh-yatasecurityinsight}"
CHART="$SRC/deploy/helm/yata"
NS="yata"
APP="yata"
KC_NS="${KEYCLOAK_NAMESPACE:-keycloak}"
REALM="${YATA_REALM:-rhdh}"
IMAGE="${YATA_IMAGE:-quay.io/nmushino/yata}"

source "${SCRIPT_DIR}/lib/colors.sh"

case "${1:-}" in deploy|status|cleanup) ;; *) echo "使用方法: $0 {deploy|status|cleanup}"; exit 1 ;; esac

oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard

image_exists() { oc image info "$IMAGE:$1" --filter-by-os=linux/amd64 >/dev/null 2>&1; }

# quay.io で最後に公開されたタグ (公開のリポジトリだけ。認証情報は送らない)
newest_tag() {
    curl -sf --max-time 30 "https://quay.io/api/v1/repository/${IMAGE#quay.io/}/tag/?limit=50&onlyActiveTags=true" \
        | python3 -c 'import json,sys
t=json.load(sys.stdin)["tags"]
print(max(t, key=lambda x: x.get("start_ts", 0))["name"] if t else "")' 2>/dev/null || true
}

image_tag() {
    local tag="${YATA_VERSION:-}"
    if [ -z "$tag" ]; then
        if image_exists latest; then tag=latest; else tag="$(newest_tag)"; fi
    fi
    if [ -n "$tag" ] && image_exists "$tag"; then echo "$tag"; return 0; fi
    echo -e "${RED}イメージを取得できません: ${IMAGE}:${tag:-(タグなし)}${RESET}" >&2
    return 1
}

# Keycloak にクライアントと3つのグループを作り、クライアントの秘密の値だけを出力する
keycloak_client() { # <Keycloak の URL> <Yata のホスト名> <管理者> <パスワード>
    KC="$1" REALM="$REALM" APP_HOST="$2" ADMIN_USER="$3" ADMIN_PASS="$4" python3 -I - <<'PY'
import json, os, sys, urllib.error, urllib.parse, urllib.request
kc, realm, host = (os.environ[k] for k in ("KC", "REALM", "APP_HOST"))

def call(method, path, token=None, body=None, form=None, ok=()):
    headers = {"Authorization": "Bearer " + token} if token else {}
    data = urllib.parse.urlencode(form).encode() if form else None
    if body is not None:
        data = json.dumps(body).encode(); headers["Content-Type"] = "application/json"
    try:
        with urllib.request.urlopen(urllib.request.Request(kc + path, data=data, method=method, headers=headers), timeout=30) as r:
            text = r.read()
            return r.status, json.loads(text) if text else None
    except urllib.error.HTTPError as e:
        if e.code in ok: return e.code, None
        sys.exit(f"Keycloak の呼び出しに失敗しました: {method} {path} (HTTP {e.code})")

token = call("POST", "/realms/master/protocol/openid-connect/token", form={
    "grant_type": "password", "client_id": "admin-cli",
    "username": os.environ["ADMIN_USER"], "password": os.environ["ADMIN_PASS"]})[1]["access_token"]
base = f"/admin/realms/{realm}"
client = {"clientId": "yata", "enabled": True, "publicClient": False, "standardFlowEnabled": True,
          "directAccessGrantsEnabled": False, "redirectUris": [f"https://{host}/*"], "webOrigins": [f"https://{host}"],
          "attributes": {"post.logout.redirect.uris": "+"}}
found = call("GET", base + "/clients?clientId=yata", token)[1]
if found:
    call("PUT", f"{base}/clients/{found[0]['id']}", token, body={**found[0], **client})
else:
    call("POST", base + "/clients", token, body=client)
cid = call("GET", base + "/clients?clientId=yata", token)[1][0]["id"]
# Yata は、アクセストークンの groups で役割を決める
call("POST", f"{base}/clients/{cid}/protocol-mappers/models", token, ok=(409,), body={
    "name": "groups", "protocol": "openid-connect", "protocolMapper": "oidc-group-membership-mapper",
    "config": {"claim.name": "groups", "full.path": "false", "access.token.claim": "true", "id.token.claim": "true"}})
# グループは作るだけ。誰を入れるかは、Keycloak の画面で決める
for group in ("yata-admin", "yata-operator", "yata-viewer"):
    call("POST", base + "/groups", token, body={"name": group}, ok=(409,))
print(call("GET", f"{base}/clients/{cid}/client-secret", token)[1]["value"])
PY
}

# Secret yata-secrets。データベースのパスワードは、最初に作った値を使い続ける (変えると、データベースに入れなくなる)
ensure_secret() { # <Keycloak のクライアントの秘密の値>
    local db_pass
    db_pass="$(oc get secret yata-secrets -n "$NS" -o 'jsonpath={.data.YATA_DB_PASSWORD}' 2>/dev/null | base64 -d || true)"
    [ -n "$db_pass" ] || db_pass="$(openssl rand -hex 24)"
    # 値はプロセスの引数に出さないよう、標準入力で渡す
    printf 'YATA_DB_PASSWORD=%s\nYATA_OIDC_CLIENT_SECRET=%s\n' "$db_pass" "$1" \
        | oc create secret generic yata-secrets -n "$NS" --from-env-file=/dev/stdin --dry-run=client -o yaml \
        | oc apply -f - >/dev/null
}

show_url() {
    local host; host="$(oc get route "$APP" -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "$host" ] || { echo -e "${YELLOW}Route がありません${RESET}"; return 0; }
    echo -e "${GREEN}Yata Security Insight: https://${host} (realm ${REALM} の yata-admin / yata-operator / yata-viewer のグループに入った人がログインできる)${RESET}"
}

deploy() {
    [ -f "$CHART/templates/postgres.yaml" ] && [ -f "$CHART/templates/route.yaml" ] || {
        echo -e "${RED}${CHART} に Postgres と Route のテンプレートがありません (datamesh-yatasecurityinsight を最新にしてください)${RESET}" >&2; exit 1; }
    command -v helm >/dev/null || { echo -e "${RED}helm がありません${RESET}" >&2; exit 1; }
    local tag apps_domain host kc_host admin_user admin_pass client_secret
    tag="$(image_tag)" || exit 1
    echo -e "${BLUE}# イメージ: ${IMAGE}:${tag}${RESET}"
    apps_domain="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
    host="${APP}-${NS}.${apps_domain}"
    kc_host="$(oc get route -n "$KC_NS" -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)"
    [ -n "$kc_host" ] || { echo -e "${RED}Keycloak の Route がありません (namespace ${KC_NS})。先に ./droneshop.sh up --only keycloak を実行してください${RESET}" >&2; exit 1; }
    secret_of() { oc get secret keycloak-initial-admin -n "$KC_NS" -o "jsonpath={.data.$1}" | base64 -d; }
    admin_user="${KEYCLOAK_ADMIN:-$(secret_of username)}"
    admin_pass="${KEYCLOAK_ADMIN_PASSWORD:-$(secret_of password)}"
    oc get project "$NS" &>/dev/null || oc new-project "$NS" >/dev/null
    client_secret="$(keycloak_client "https://$kc_host" "$host" "$admin_user" "$admin_pass")"
    ensure_secret "$client_secret"
    helm template "$APP" "$CHART" --namespace "$NS" \
        --set-string "image.repository=$IMAGE" --set-string "image.tag=$tag" \
        --set-string "publicUrl=https://$host" \
        --set-string "oidc.issuer=https://$kc_host/realms/$REALM" \
        --set-string "existingSecret=yata-secrets" \
        --set postgres.enabled=true \
        | oc apply -n "$NS" -f - >/dev/null
    # 同じタグを公開し直した場合も、新しいイメージに入れ替える (gangi.sh と同じ)
    oc rollout restart "deploy/$APP" -n "$NS" >/dev/null
    oc rollout status "deploy/$APP-postgres" -n "$NS" --timeout=600s
    oc rollout status "deploy/$APP" -n "$NS" --timeout=600s
    show_url
}

cleanup() {
    oc get project "$NS" &>/dev/null || { echo "${NS} はありません"; return 0; }
    if [ "${YATA_PURGE:-0}" = 1 ]; then oc delete project "$NS"; return 0; fi
    oc delete -n "$NS" --ignore-not-found route/"$APP" service/"$APP" service/"$APP-postgres" \
        deployment/"$APP" deployment/"$APP-postgres"
    echo -e "${YELLOW}データベースの PVC と Secret は残しています (YATA_PURGE=1 で削除)${RESET}"
}

case "$1" in
    deploy)  deploy ;;
    status)  oc get deploy,pod,route -n "$NS"; show_url ;;
    cleanup) cleanup ;;
esac
