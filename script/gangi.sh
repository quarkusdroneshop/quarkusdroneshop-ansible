#!/bin/bash
# =============================================================================
# Script Name: gangi.sh
# Description: Gangi Performance Suite (負荷テストツール。datamesh-gangiperformancesuite/) を
#   OpenShift にデプロイする。本体と記録用ブラウザのイメージは quay.io から取得し、deploy/openshift.yaml を適用する。
#   イメージは、datamesh-gangiperformancesuite の GitHub Actions が公開する (ここではビルドしない)。
#   リソース名と namespace は gangi。
#
# Usage:
#   ./script/gangi.sh deploy    - (再) デプロイ
#   ./script/gangi.sh status    - 状態と URL を表示
#   ./script/gangi.sh cleanup   - 削除 (レポートを保存した PVC と Secret は残す。GANGI_PURGE=1 で namespace ごと削除)
#
# 環境変数 (任意):
#   GANGI_DIR             ソースの場所 (既定: ../datamesh-gangiperformancesuite)
#   GANGI_VERSION         配備するイメージのタグ (既定: latest。例: 0.3.0、dev)
#   GANGI_IMAGE_REGISTRY  イメージの置き場所 (既定: quay.io/nmushino)
#   GANGI_ALLOWED_HOSTS   負荷をかけてよいホスト (カンマ区切り)。未指定なら A サイトの web の Route
#   GANGI_REALM           ログインに使う Keycloak の realm (既定: rhdh)
#   GANGI_ROLE            指定すると、この realm ロールを持つ人だけが使える (未指定ならログインできた人)
#   KEYCLOAK_NAMESPACE / KEYCLOAK_ADMIN / KEYCLOAK_ADMIN_PASSWORD  (既定: keycloak / Secret keycloak-initial-admin)
#   SITE_KUBECONFIG_A     A サイトの kubeconfig (droneshop.sh の gangi ステージが渡す)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC="${GANGI_DIR:-$REPO_ROOT/../datamesh-gangiperformancesuite}"
NS="gangi"
APP="gangi"
KC_NS="${KEYCLOAK_NAMESPACE:-keycloak}"
REALM="${GANGI_REALM:-rhdh}"
VERSION="${GANGI_VERSION:-latest}"
REGISTRY="${GANGI_IMAGE_REGISTRY:-quay.io/nmushino}"

source "${SCRIPT_DIR}/lib/colors.sh"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/demo-ns.sh"   # 1 クラスタ構成は、A の Namespace が違う

case "${1:-}" in deploy|status|cleanup) ;; *) echo "使用方法: $0 {deploy|status|cleanup}"; exit 1 ;; esac

oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard

# 許可ホスト: 指定 > A サイトの web の Route > いま入っている値。どれも無ければ固定の許可は無し (画面で登録する)
allowed_hosts() {
    local h="${GANGI_ALLOWED_HOSTS:-}"
    if [ -z "$h" ] && [ -n "${SITE_KUBECONFIG_A:-}" ] && [ -f "${SITE_KUBECONFIG_A}" ]; then
        h="$(KUBECONFIG="$SITE_KUBECONFIG_A" oc get route web -n "$(demo_ns_of A)" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    fi
    [ -n "$h" ] || h="$(oc get configmap "$APP" -n "$NS" -o jsonpath='{.data.GANGI_ALLOWED_HOSTS}' 2>/dev/null || true)"
    echo "${h:--}"
}

# Keycloak にクライアントを作り、接続情報を Secret gangi-oidc に入れる。秘密の値は画面やログに出さない
ensure_oidc() {
    local host kc_host admin_user admin_pass client_secret
    host="$(oc get route "$APP" -n "$NS" -o jsonpath='{.spec.host}')"
    kc_host="$(oc get route -n "$KC_NS" -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)"
    [ -n "$kc_host" ] || { echo -e "${RED}Keycloak の Route がありません (namespace ${KC_NS})。先に ./droneshop.sh up --only keycloak を実行してください${RESET}" >&2; exit 1; }
    secret_of() { oc get secret keycloak-initial-admin -n "$KC_NS" -o "jsonpath={.data.$1}" | base64 -d; }
    admin_user="${KEYCLOAK_ADMIN:-$(secret_of username)}"
    admin_pass="${KEYCLOAK_ADMIN_PASSWORD:-$(secret_of password)}"
    client_secret="$(KC="https://$kc_host" REALM="$REALM" APP_HOST="$host" ROLE="${GANGI_ROLE:-}" ADMIN_USER="$admin_user" ADMIN_PASS="$admin_pass" python3 -I - <<'PY'
import json, os, sys, urllib.error, urllib.parse, urllib.request
kc, realm, host, role = (os.environ[k] for k in ("KC", "REALM", "APP_HOST", "ROLE"))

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
client = {"clientId": "gangi", "enabled": True, "publicClient": False, "standardFlowEnabled": True,
          "directAccessGrantsEnabled": False, "redirectUris": [f"https://{host}/*"], "webOrigins": [f"https://{host}"],
          "attributes": {"post.logout.redirect.uris": "+"}}
found = call("GET", base + "/clients?clientId=gangi", token)[1]
if found:
    call("PUT", f"{base}/clients/{found[0]['id']}", token, body={**found[0], **client})
else:
    call("POST", base + "/clients", token, body=client)
cid = call("GET", base + "/clients?clientId=gangi", token)[1][0]["id"]
# ロールは作るだけ。誰に付けるかは、Keycloak の画面で決める
if role:
    call("POST", base + "/roles", token, body={"name": role}, ok=(409,))
print(call("GET", f"{base}/clients/{cid}/client-secret", token)[1]["value"])
PY
)"
    # 値はプロセスの引数に出さないよう、標準入力で渡す
    { printf 'GANGI_OIDC_ISSUER=https://%s/realms/%s\nGANGI_OIDC_CLIENT_ID=gangi\nGANGI_OIDC_CLIENT_SECRET=%s\n' "$kc_host" "$REALM" "$client_secret"
      [ -z "${GANGI_ROLE:-}" ] || printf 'GANGI_OIDC_ROLE=%s\n' "$GANGI_ROLE"; } \
        | oc create secret generic gangi-oidc -n "$NS" --from-env-file=/dev/stdin --dry-run=client -o yaml \
        | oc apply -f - >/dev/null
}

show_url() {
    local host; host="$(oc get route "$APP" -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "$host" ] || { echo -e "${YELLOW}Route がありません${RESET}"; return 0; }
    echo -e "${GREEN}Gangi Performance Suite: https://${host} (Keycloak の realm ${REALM} のユーザーでログイン)${RESET}"
}

deploy() {
    [ -f "$SRC/deploy/openshift.yaml" ] || { echo -e "${RED}${SRC}/deploy/openshift.yaml が見つかりません (git clone https://github.com/nmushino/datamesh-gangiperformancesuite)${RESET}" >&2; exit 1; }
    local hosts image
    # Recreate なので、イメージが取得できないまま適用すると止まったままになる。先に確かめる
    for image in "$REGISTRY/gangi:$VERSION" "$REGISTRY/gangi-recorder:$VERSION"; do
        oc image info "$image" --filter-by-os=linux/amd64 >/dev/null || { echo -e "${RED}イメージを取得できません: ${image}${RESET}" >&2; exit 1; }
    done
    oc get project "$NS" &>/dev/null || oc new-project "$NS" >/dev/null
    hosts="$(allowed_hosts)"
    echo -e "${BLUE}# 負荷をかけてよいホスト: ${hosts}${RESET}"
    echo -e "${BLUE}# イメージ: ${REGISTRY}/gangi:${VERSION}${RESET}"
    sed -e "s|^\( *GANGI_ALLOWED_HOSTS:\).*|\1 \"${hosts}\"|" \
        -e "s|quay.io/nmushino/\(gangi[a-z-]*\):latest|${REGISTRY}/\1:${VERSION}|" \
        "$SRC/deploy/openshift.yaml" | oc apply -n "$NS" -f - >/dev/null
    ensure_oidc

    # 負荷エージェントがある場合は、本体と同じイメージにそろえる
    if oc get deploy gangi-worker -n "$NS" &>/dev/null; then
        oc annotate deploy/gangi-worker -n "$NS" image.openshift.io/triggers- >/dev/null
        oc set image deploy/gangi-worker -n "$NS" "gangi=$REGISTRY/gangi:$VERSION" >/dev/null
        oc rollout restart deploy/gangi-worker -n "$NS" >/dev/null
        oc rollout status deploy/gangi-worker -n "$NS" --timeout=600s
    fi
    # 同じタグを取り直す場合と、ConfigMap だけが変わった場合も反映する
    oc rollout restart "deploy/$APP" -n "$NS" >/dev/null
    oc rollout status "deploy/$APP" -n "$NS" --timeout=600s
    show_url
}

cleanup() {
    oc get project "$NS" &>/dev/null || { echo "${NS} はありません"; return 0; }
    if [ "${GANGI_PURGE:-0}" = 1 ]; then oc delete project "$NS"; return 0; fi
    oc delete -n "$NS" --ignore-not-found route/"$APP" service/"$APP" deployment/"$APP" \
        buildconfig/"$APP" buildconfig/gangi-recorder imagestream/"$APP" imagestream/gangi-recorder
    echo -e "${YELLOW}レポートの PVC と Secret は残しています (GANGI_PURGE=1 で削除)${RESET}"
}

case "$1" in
    deploy)  deploy ;;
    status)  oc get deploy,pod,route -n "$NS"; show_url ;;
    cleanup) cleanup ;;
esac
