#!/usr/bin/env bash
# =============================================================================
# git にあるデータプロダクト、用語、契約を、まとめて OpenMetadata に登録する
#
#   script/openmetadata-register-all.sh            何を登録するかを表示する (何も変えない)
#   script/openmetadata-register-all.sh --apply    登録する (すでにあるものは上書きしない)
#
# 接続先: OM_HOST (無ければ、Route openmetadata から取る。KUBECONFIG は OpenMetadata のあるクラスタ)
# トークン: OM_TOKEN (無ければ、管理者でログインして ingestion-bot のトークンを取る。表示も保存もしない)
#   管理者は OM_ADMIN_EMAIL / OM_ADMIN_PASSWORD (既定は、初期値)
# ASSUME_YES=1 なら、確認の yes を自動で入力する (droneshop.sh up が使う)
# =============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATAPRODUCTS_DIR="${DATAPRODUCTS_DIR:-$ROOT_DIR/../datamesh-dataproducts}"
PYTHON="${PYTHON:-python3}"

case "${1:-}" in
    --apply) apply=(--apply) ;;
    "") apply=() ;;
    *) echo "使い方: $0 [--apply]" >&2; exit 2 ;;
esac
[ -d "$DATAPRODUCTS_DIR/metadata" ] || { echo "datamesh-dataproducts がありません: $DATAPRODUCTS_DIR" >&2; exit 1; }

if [ -z "${OM_HOST:-}" ]; then
    host="$(oc get route openmetadata -n openmetadata -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "$host" ] || { echo "OpenMetadata の Route がありません (OM_HOST で指定できます)" >&2; exit 1; }
    OM_HOST="https://$host"
fi

# DB の復元や再起動の直後は、まだ応答しないことがある。応答するまで待つ
ready=""
for _ in $(seq 1 "${OM_WAIT_TRIES:-60}"); do
    if curl -skf -o /dev/null --max-time 10 "${OM_HOST%/}/api/v1/system/version"; then ready=1; break; fi
    sleep "${OM_WAIT_SECONDS:-10}"
done
[ -n "$ready" ] || { echo "OpenMetadata が応答しません: $OM_HOST" >&2; exit 1; }

fetch_token() {
    OM_HOST="$OM_HOST" "$PYTHON" - <<'PY'
import base64, json, os, ssl, urllib.request
base = os.environ["OM_HOST"].rstrip("/")
context = ssl.create_default_context()
context.check_hostname = False
context.verify_mode = ssl.CERT_NONE


def call(path, data=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(base + path, data=json.dumps(data).encode() if data else None, headers=headers)
    return json.load(urllib.request.urlopen(request, timeout=30, context=context))


password = base64.b64encode(os.environ.get("OM_ADMIN_PASSWORD", "admin").encode()).decode()
token = call("/api/v1/users/login", {"email": os.environ.get("OM_ADMIN_EMAIL", "admin@open-metadata.org"),
                                     "password": password})["accessToken"]
if os.environ.get("OM_TOKEN_KIND") == "admin":
    print(token)
    raise SystemExit
bot = call("/api/v1/bots/name/ingestion-bot", token=token)
print(call("/api/v1/users/auth-mechanism/" + bot["botUser"]["id"], token=token)["config"]["JWTToken"])
PY
}
if [ -z "${OM_TOKEN:-}" ]; then
    OM_TOKEN="$(fetch_token 2>/dev/null)" && [ -n "$OM_TOKEN" ] ||
        { echo "OpenMetadata のトークンを取れません (OM_TOKEN か OM_ADMIN_PASSWORD を指定してください)" >&2; exit 1; }
fi
export OM_HOST OM_TOKEN

failed=()
run() { # <名前> <引数...>: 1 つ失敗しても続け、最後にまとめて知らせる
    local name="$1"; shift
    echo "== $name"
    if [ "${#apply[@]}" -gt 0 ] && [ "${ASSUME_YES:-0}" = 1 ]; then
        echo yes | "$PYTHON" "$ROOT_DIR/script/openmetadata-$name.py" "$@" "${apply[@]}" || failed+=("$name")
    else
        "$PYTHON" "$ROOT_DIR/script/openmetadata-$name.py" "$@" ${apply[@]+"${apply[@]}"} || failed+=("$name")
    fi
}

# 順番: データプロダクトとトピック → 用語 (紐付けに必要) → 契約の説明
run register-factory-products
run register-git-products "$DATAPRODUCTS_DIR"
run register-factory-glossary
run register-git-glossary
run import-contracts "$DATAPRODUCTS_DIR/metadata"

# 画面の一覧 (ドメイン、データプロダクトなど) は検索の索引から出る。DB を戻しただけでは索引が空のままなので、作り直す。
# 起動は管理者のトークンが要る (ingestion-bot ではできない)。失敗しても、登録の結果は変えない
reindex() {
    local admin code
    admin="$(OM_TOKEN_KIND=admin fetch_token 2>/dev/null)" && [ -n "$admin" ] || return 1
    code="$(printf 'Authorization: Bearer %s\n' "$admin" | curl -sk --max-time 60 -o /dev/null -w '%{http_code}' \
        -X POST -H @- "${OM_HOST%/}/api/v1/apps/trigger/SearchIndexingApplication")" || return 1
    case "$code" in 2??) ;; *) echo "HTTP $code" >&2; return 1 ;; esac
}
if [ "${#apply[@]}" -gt 0 ]; then
    if reindex; then echo "検索の索引の作り直しを開始しました (数分かかります)"
    else echo "検索の索引を作り直せませんでした。画面の Settings → Applications → Search Indexing で Run Now してください" >&2; fi
fi

[ "${#failed[@]}" -eq 0 ] || { echo "失敗した登録: ${failed[*]}" >&2; exit 1; }
echo "完了"
