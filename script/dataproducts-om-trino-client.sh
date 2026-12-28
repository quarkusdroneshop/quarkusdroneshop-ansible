#!/usr/bin/env bash
# OpenMetadata が Trino (OAuth2) に接続するための Keycloak クライアント `openmetadata-trino` を、サイトごとに用意する。
#
#   - サービスアカウント付きのクライアント (ブラウザログインなし) を作る。既にあれば再利用する。
#   - アクセストークンの `aud` に `trino-coordinator` を加える Audience Mapper を付ける
#     (Trino は、クライアント ID の `trino-coordinator` を `aud` に持つトークンだけを受け入れる)。
#   - アクセストークンの有効期間を 24 時間にする (更新は、ハブの CronJob が 6 時間ごとに行う)。
#   - トークンを実際に (scope=openid 付きで) 取り、Trino の HTTPS の Route に `SELECT 1` を送って、200 を確かめる。
#   - 取り込みの接続情報を、ハブのクラスタに書く:
#       Secret    openmetadata-trino-oidc (ai-agent-platform) の <SITE>SITE_CLIENT_SECRET
#       ConfigMap trino-token-config      (ai-agent-platform) の <SITE>SITE_ISSUER / <SITE>SITE_HOSTPORT
#
# 使い方 (サイトごとに 1 回。A / B / C):
#   oc login <そのサイトのクラスタ>                     # KUBECONFIG は、そのサイトのものにしておく
#   HUB_KUBECONFIG=/path/to/hub/kubeconfig SITE=A ./script/dataproducts-om-trino-client.sh
#
# 秘密 (Keycloak の管理者の資格情報、クライアントの秘密、トークン) は、画面にも引数にも出さない。
# DRY_RUN=1 で、書き込みをせずに、これから行うことだけを表示する。
set -euo pipefail

SITE="${SITE:?SITE=A|B|C を指定してください}"
case "${SITE}" in A | B | C) ;; *) echo "SITE は A / B / C です" >&2; exit 2 ;; esac
HUB_KUBECONFIG="${HUB_KUBECONFIG:?ハブのクラスタの kubeconfig を HUB_KUBECONFIG に指定してください}"
[ -f "${HUB_KUBECONFIG}" ] || { echo "HUB_KUBECONFIG が見つかりません: ${HUB_KUBECONFIG}" >&2; exit 2; }
NAMESPACE="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
KEYCLOAK_NAMESPACE="${KEYCLOAK_NAMESPACE:-keycloak}"
REALM="${KEYCLOAK_REALM:-sso}"
HUB_NAMESPACE="${HUB_NAMESPACE:-ai-agent-platform}"
CLIENT_ID="${OM_TRINO_CLIENT_ID:-openmetadata-trino}"
LIFESPAN="${OM_TRINO_TOKEN_LIFESPAN:-86400}"
DRY_RUN="${DRY_RUN:-0}"
PREFIX="${SITE}SITE"

command -v oc >/dev/null || { echo "oc が必要です" >&2; exit 2; }
command -v python3 >/dev/null || { echo "python3 が必要です" >&2; exit 2; }

oc get secret keycloak-initial-admin -n "${KEYCLOAK_NAMESPACE}" >/dev/null \
    || { echo "Secret keycloak-initial-admin が ${KEYCLOAK_NAMESPACE} にありません (サイトのクラスタにログインしていますか)" >&2; exit 1; }

KC_HOST="$(oc get route keycloak -n "${KEYCLOAK_NAMESPACE}" -o jsonpath='{.spec.host}')"
TRINO_HOST="$(oc get route dataproducts-trino -n "${NAMESPACE}" -o jsonpath='{.spec.host}')"
[ -n "${KC_HOST}" ] && [ -n "${TRINO_HOST}" ] || { echo "Keycloak または Trino の Route が見つかりません" >&2; exit 1; }
ISSUER="https://${KC_HOST}/realms/${REALM}"

echo "サイト ${SITE}: Keycloak=${ISSUER} / Trino=https://${TRINO_HOST} / クライアント=${CLIENT_ID} / トークン有効=${LIFESPAN} 秒"
if [ "${DRY_RUN}" = "1" ]; then
    echo "[DRY_RUN] クライアントと Audience Mapper を作成/更新し、トークンで Trino に SELECT 1 を送り、ハブ (${HUB_NAMESPACE}) に ${PREFIX}_CLIENT_SECRET / ${PREFIX}_ISSUER / ${PREFIX}_HOSTPORT を書きます。"
    exit 0
fi

# 管理者の資格情報は、環境変数で Python に渡す (コマンドの引数に出さない)。
KC_ADMIN_USER="$(oc get secret keycloak-initial-admin -n "${KEYCLOAK_NAMESPACE}" -o jsonpath='{.data.username}' | base64 -d)"
KC_ADMIN_PASS="$(oc get secret keycloak-initial-admin -n "${KEYCLOAK_NAMESPACE}" -o jsonpath='{.data.password}' | base64 -d)"
export KC_ADMIN_USER KC_ADMIN_PASS ISSUER CLIENT_ID LIFESPAN TRINO_HOST KC_BASE="https://${KC_HOST}" REALM

# クライアントの秘密は、標準出力ではなく、一時ファイル (600) に書いて、そこからハブの Secret に入れる。
SECRET_FILE="$(mktemp)"
chmod 600 "${SECRET_FILE}"
trap 'rm -f "${SECRET_FILE}"' EXIT
export SECRET_FILE

python3 - <<'PY'
import base64, json, os, ssl, sys, urllib.error, urllib.parse, urllib.request

kc, realm, cid = os.environ["KC_BASE"], os.environ["REALM"], os.environ["CLIENT_ID"]
lifespan = int(os.environ["LIFESPAN"])
ctx = ssl.create_default_context()


def call(method, url, token=None, body=None, form=None):
    data, headers = None, {}
    if form is not None:
        data, headers = urllib.parse.urlencode(form).encode(), {"Content-Type": "application/x-www-form-urlencoded"}
    elif body is not None:
        data, headers = json.dumps(body).encode(), {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data, headers, method=method), timeout=30, context=ctx) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read()[:200].decode("utf-8", "replace")


st, tok = call("POST", kc + "/realms/master/protocol/openid-connect/token", form=dict(
    grant_type="password", client_id="admin-cli", username=os.environ["KC_ADMIN_USER"], password=os.environ["KC_ADMIN_PASS"]))
if st != 200:
    sys.exit("Keycloak の管理者トークンを取得できません (HTTP %s)" % st)
admin = tok["access_token"]
base = "%s/admin/realms/%s" % (kc, realm)

st, found = call("GET", "%s/clients?clientId=%s" % (base, urllib.parse.quote(cid)), admin)
want = dict(clientId=cid, protocol="openid-connect", publicClient=False, serviceAccountsEnabled=True, standardFlowEnabled=False,
            directAccessGrantsEnabled=False, implicitFlowEnabled=False,
            description="OpenMetadata が Trino (OAuth2) のメタデータを取り込むための読み取り用クライアント",
            attributes={"access.token.lifespan": str(lifespan)})
if found:
    uid = found[0]["id"]
    cur = call("GET", "%s/clients/%s" % (base, uid), admin)[1]
    cur.update({k: v for k, v in want.items() if k != "attributes"})
    cur["attributes"] = {**(cur.get("attributes") or {}), **want["attributes"]}
    st, _ = call("PUT", "%s/clients/%s" % (base, uid), admin, cur)
    print("  クライアント %s: 既存を更新 (HTTP %s)" % (cid, st))
else:
    st, _ = call("POST", base + "/clients", admin, want)
    uid = call("GET", "%s/clients?clientId=%s" % (base, urllib.parse.quote(cid)), admin)[1][0]["id"]
    print("  クライアント %s: 作成 (HTTP %s)" % (cid, st))

MAPPER = "aud-trino-coordinator"
maps = call("GET", "%s/clients/%s/protocol-mappers/models" % (base, uid), admin)[1] or []
mapper = {"name": MAPPER, "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
          "config": {"included.client.audience": "trino-coordinator", "id.token.claim": "false", "access.token.claim": "true"}}
cur = next((m for m in maps if m["name"] == MAPPER), None)
if cur:
    mapper["id"] = cur["id"]
    st, _ = call("PUT", "%s/clients/%s/protocol-mappers/models/%s" % (base, uid, cur["id"]), admin, mapper)
else:
    st, _ = call("POST", "%s/clients/%s/protocol-mappers/models" % (base, uid), admin, mapper)
print("  Audience Mapper (%s): HTTP %s" % (MAPPER, st))

secret = call("GET", "%s/clients/%s/client-secret" % (base, uid), admin)[1]["value"]
open(os.environ["SECRET_FILE"], "w").write(secret)

# 実際にトークンを取り、中身 (aud・有効期間) を確かめ、Trino に SELECT 1 を送る。
st, t = call("POST", os.environ["ISSUER"] + "/protocol/openid-connect/token",
             form=dict(grant_type="client_credentials", client_id=cid, client_secret=secret,
                       scope="openid"))   # Trino は userinfo でトークンを検証し、openid スコープを要求する
if st != 200:
    sys.exit("クライアントのトークンを取得できません (HTTP %s)" % st)
at = t["access_token"]
p = at.split(".")[1]
claims = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
aud = claims.get("aud")
aud = [aud] if isinstance(aud, str) else (aud or [])
print("  トークン: aud=%s | 有効 %s 秒" % (aud, claims["exp"] - claims["iat"]))
if "trino-coordinator" not in aud:
    sys.exit("トークンの aud に trino-coordinator がありません。Audience Mapper を確認してください")
req = urllib.request.Request("https://%s/v1/statement" % os.environ["TRINO_HOST"], b"SELECT 1",
                             {"Authorization": "Bearer " + at, "X-Trino-User": "openmetadata"}, method="POST")
try:
    with urllib.request.urlopen(req, timeout=30, context=ctx) as r:
        code = r.status
except urllib.error.HTTPError as e:
    code = e.code
print("  Trino (HTTPS) の応答: %s" % code)
if code != 200:
    sys.exit("Trino が、このトークンを受け入れませんでした (HTTP %s)。ハブには何も書きません" % code)
PY

echo "ハブ (${HUB_NAMESPACE}) に、接続情報を書きます..."
HUBOC=(oc --kubeconfig "${HUB_KUBECONFIG}" -n "${HUB_NAMESPACE}")
"${HUBOC[@]}" get secret openmetadata-trino-oidc >/dev/null 2>&1 || "${HUBOC[@]}" create secret generic openmetadata-trino-oidc >/dev/null
"${HUBOC[@]}" get configmap trino-token-config >/dev/null 2>&1 || "${HUBOC[@]}" create configmap trino-token-config >/dev/null

# 秘密は、引数に出さず、標準入力の JSON パッチで渡す (KEY は、パッチを作る python3 に渡す)。
PATCH_KEY="${PREFIX}_CLIENT_SECRET"
export PATCH_KEY
python3 -c '
import json, os
print(json.dumps({"stringData": {os.environ["PATCH_KEY"]: open(os.environ["SECRET_FILE"]).read()}}))' \
    | "${HUBOC[@]}" patch secret openmetadata-trino-oidc --type merge --patch-file /dev/stdin >/dev/null
"${HUBOC[@]}" patch configmap trino-token-config --type merge \
    -p "{\"data\":{\"${PREFIX}_ISSUER\":\"${ISSUER}\",\"${PREFIX}_HOSTPORT\":\"${TRINO_HOST}:443\"}}" >/dev/null

echo "完了: サイト ${SITE}。ハブの Secret openmetadata-trino-oidc に ${PREFIX}_CLIENT_SECRET、ConfigMap trino-token-config に ${PREFIX}_ISSUER / ${PREFIX}_HOSTPORT を書きました。"
