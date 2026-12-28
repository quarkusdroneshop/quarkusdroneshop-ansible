#!/usr/bin/env bash
# production-control の担当者画面のログインを用意する (B クラスタ)。何度実行してもよい。
#   KUBECONFIG=<B の kubeconfig> ./script/production-oidc.sh [担当者にする既存ユーザー (既定: admin)]
# Keycloak (realm sso) にクライアント production-control とロール operator を作り、ユーザーに operator を付ける。
# droneshop.sh の cicd ステージ (B) からも呼ぶ (ASSUME_YES=1 で確認を省く)。
# 接続情報は Secret production-oidc に入れる。秘密の値は画面に出さない。Route はアプリの deploy/base にある。
set -euo pipefail
NS="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
KC_NS="${KEYCLOAK_NAMESPACE:-keycloak}"
REALM="${KEYCLOAK_REALM:-sso}"
USER_NAME="${1:-admin}"

KC_HOST="$(oc get route -n "$KC_NS" -o jsonpath='{.items[0].spec.host}')"
APP_HOST="production-control-$NS.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
echo "接続先: $(oc whoami --show-server)"
echo "Keycloak: https://$KC_HOST  realm: $REALM"
echo "画面: https://$APP_HOST  担当者: $USER_NAME"
if [ "${ASSUME_YES:-0}" != 1 ]; then
    read -rp "この内容で作成しますか？(yes/no): " a; [ "$a" = yes ] || { echo "中止しました"; exit 1; }
fi

secret_of() { oc get secret keycloak-initial-admin -n "$KC_NS" -o "jsonpath={.data.$1}" | base64 -d; }
CLIENT_SECRET="$(KC="https://$KC_HOST" REALM="$REALM" APP_HOST="$APP_HOST" TARGET_USER="$USER_NAME" \
    ADMIN_USER="$(secret_of username)" ADMIN_PASS="$(secret_of password)" python3 - <<'PY'
import json, os, sys, urllib.error, urllib.parse, urllib.request
kc, realm, host, user = (os.environ[k] for k in ("KC", "REALM", "APP_HOST", "TARGET_USER"))

def call(method, path, token=None, body=None, form=None, ok=()):
    headers = {"Authorization": "Bearer " + token} if token else {}
    data = None
    if form: data = urllib.parse.urlencode(form).encode()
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
client = {"clientId": "production-control", "enabled": True, "publicClient": False, "standardFlowEnabled": True,
          "directAccessGrantsEnabled": False, "redirectUris": [f"https://{host}/*"], "webOrigins": [f"https://{host}"]}
found = call("GET", base + "/clients?clientId=production-control", token)[1]
if found:
    call("PUT", f"{base}/clients/{found[0]['id']}", token, body={**found[0], **client})
else:
    call("POST", base + "/clients", token, body=client)
cid = call("GET", base + "/clients?clientId=production-control", token)[1][0]["id"]
call("POST", base + "/roles", token, body={"name": "operator"}, ok=(409,))
role = call("GET", base + "/roles/operator", token)[1]
users = call("GET", f"{base}/users?exact=true&username={urllib.parse.quote(user)}", token)[1]
if not users: sys.exit(f"ユーザーがいません: {user}")
call("POST", f"{base}/users/{users[0]['id']}/role-mappings/realm", token, body=[role])
print(call("GET", f"{base}/clients/{cid}/client-secret", token)[1]["value"])
PY
)"

# 値はプロセスの引数に出さないよう、標準入力で渡す
printf 'enabled=true\nauth-server-url=https://%s/realms/%s\nclient-id=production-control\nclient-secret=%s\n' \
    "$KC_HOST" "$REALM" "$CLIENT_SECRET" \
    | oc create secret generic production-oidc -n "$NS" --from-env-file=/dev/stdin --dry-run=client -o yaml \
    | oc apply -f - >/dev/null
echo "Secret production-oidc を更新しました。"
if oc get deployment production-control -n "$NS" >/dev/null 2>&1; then
    oc rollout restart deployment/production-control -n "$NS"
else
    echo "production-control はまだ配備されていません。配備のときに Secret が読まれます。"
fi
