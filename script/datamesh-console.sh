#!/bin/bash
# =============================================================================
# Script Name: datamesh-console.sh
# Description: Datamesh Console / OpsManager (datamesh-console/) を OpenShift にデプロイする。
#   - Python 標準ライブラリのみの HTTP サーバー (app.py)。OpenShift の Python S2I イメージで
#     バイナリビルドし、Deployment + Service + Route (edge TLS) を作成する。
#   - 設定 (OpenMetadata URL / トークン / リンク) は画面の設定ダイアログから変更でき、
#     Pod 内の /tmp に保存される (ローカルの settings.json は ビルドに含めない = トークン流出防止)。
#
# Usage:
#   ./script/datamesh-console.sh deploy    - ビルドして (再) デプロイ
#   ./script/datamesh-console.sh status    - 状態と URL を表示
#   ./script/datamesh-console.sh cleanup   - 削除
#
# 環境変数 (任意):
#   DATAMESH_CONSOLE_NS      namespace (既定: datamesh-console)
#   OPENMETADATA_URL         OpenMetadata の URL (既定: 同クラスタの openmetadata Route)
#   FLINK_URL / APICURIO_URL / LAKEKEEPER_URL / TRINO_URL / KAFKA_BOOTSTRAP
#                            ライブデータ取得先 (FLINK_URL / APICURIO_URL はカンマ区切りで複数可)。
#                            未指定なら Route から自動検出する (下記)。1 つも無いときはモックデータで動く。
#   SITE_KUBECONFIG_A/B/C    A/B/C サイトの kubeconfig。あれば各サイトの Flink / Apicurio の Route を検出して
#                            合算する (droneshop.sh の console ステージが渡す)。無ければこのクラスタの
#                            Route / Service を探す。
#   OM_ADMIN_EMAIL / OM_ADMIN_PASSWORD  OpenMetadata の ingestion-bot JWT 取得用 (既定 admin@open-metadata.org / admin)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONSOLE_DIR="${DATAMESH_CONSOLE_DIR:-$REPO_ROOT/../datamesh-console}"
NS="${DATAMESH_CONSOLE_NS:-datamesh-console}"
APP="datamesh-console"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
source "${SCRIPT_DIR}/lib/console-restore.sh"
source "${SCRIPT_DIR}/lib/demo-ns.sh"

usage() {
    echo "使用方法: $0 {deploy|status|cleanup}"
}
case "${1:-}" in deploy|status|cleanup) ;; *) usage; exit 1 ;; esac

oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard
[ -f "$CONSOLE_DIR/app.py" ] || { echo -e "${RED}${CONSOLE_DIR}/app.py が見つかりません${RESET}" >&2; exit 1; }

# 各サイトの Route から FLINK_URL / APICURIO_URL と UI リンクを決め、OpenMetadata の JWT を Secret にする。
# 既に環境変数で指定されている値は上書きしない。
_site_get() { # kubeconfig args...
    local kc="$1"; shift
    if [ -n "$kc" ]; then KUBECONFIG="$kc" oc "$@" 2>/dev/null; else oc "$@" 2>/dev/null; fi
}
# 1 クラスタ構成では、サイトは Namespace で分かれるので、ROUTE_NS にその Namespace を入れて探す範囲を絞る
ROUTE_NS=""
_scope() { if [ -n "$ROUTE_NS" ]; then printf -- '-n %s' "$ROUTE_NS"; else printf -- '-A'; fi; }
_route_host() { # kubeconfig route-name
    _site_get "$1" get route $(_scope) -o jsonpath="{range .items[?(@.metadata.name==\"$2\")]}{.spec.host}{end}"
}
# 各サイトで Lakekeeper / Trino / MinIO に Route (edge TLS) が無ければ作る。
# 注意: Trino / MinIO は認証なしの構成なので、Route を作るとインターネットから到達できる (デモ用途)。
# 作りたくないときは DATAMESH_CREATE_ROUTES=0。
_ensure_routes() { # kubeconfig
    local kc="$1" def name svc port ns
    for def in "dataproducts-lakekeeper-ui:dataproducts-lakekeeper:8181" "dataproducts-trino:trino:8080" \
               "dataproducts-minio:dataproducts-minio:9000" "dataproducts-minio-console:dataproducts-minio-console:9001"; do
        name="${def%%:*}"; def="${def#*:}"; svc="${def%%:*}"; port="${def##*:}"
        [ -z "$(_route_host "$kc" "$name" || true)" ] || continue
        if [ -n "$ROUTE_NS" ]; then
            ns=""; if _site_get "$kc" get svc "$svc" -n "$ROUTE_NS" >/dev/null; then ns="$ROUTE_NS"; fi
        else
            ns="$(_site_get "$kc" get svc -A --no-headers | awk -v n="$svc" '$2==n{if(!f)f=$1} END{print f}' || true)"
        fi
        [ -n "$ns" ] || continue
        _site_get "$kc" create route edge "$name" --service="$svc" --port="$port" -n "$ns" >/dev/null \
            && echo -e "${GREEN}  Route ${name} を作成しました (${ns})${RESET}" || true
    done
}

# Kafka Console の API (8080) には Service が無い (Operator が作るのは画面だけ) ので、足す
_console_api_service() { # kubeconfig namespace
    printf '%s\n' 'apiVersion: v1' 'kind: Service' 'metadata: {name: shop-console-console-api}' \
        'spec:' '  selector: {app.kubernetes.io/instance: shop-console-console-deployment}' \
        '  ports: [{port: 8080, targetPort: 8080}]' \
        | KUBECONFIG="$1" oc apply -n "$2" -f - >/dev/null || echo "  Kafka Console の API の Service を作れません ($2)" >&2
}

# 検出できなかった値は、いま動いている Deployment の値を引き継ぐ。
# (サイトの kubeconfig の期限切れなどで検出に失敗しても、接続先が空になって Kafka の巡回が止まらないようにする)
# 認証系は、指定が無ければ Keycloak / orchestrator の Route から決め、AUTH_ENFORCE は既存値を保つ (新規は true)。
preserve_live_env() {
    local ns="$1" k cur kh oh
    for k in SITE_A_BOOTSTRAP SITE_B_BOOTSTRAP SITE_C_BOOTSTRAP SITE_A_REGISTRY SITE_B_REGISTRY SITE_C_REGISTRY FLINK_URL APICURIO_URL LAKEKEEPER_URL TRINO_URL MINIO_URL KAFKA_BOOTSTRAP FLINK_UI_URL KAFKA_CONSOLE_URL APICURIO_UI_URL LAKEKEEPER_UI_URL MINIO_UI_URL TRINO_UI_URL DEVELOPERHUB_UI_URL SKUPPER_NAMESPACE SKUPPER_SITE SKUPPER_UI_URL TRINO_TOKEN_URL TRINO_CLIENT_ID OIDC_ISSUER ORCHESTRATOR_URL AUTH_ENFORCE; do
        [ -z "${!k:-}" ] || continue
        cur="$(oc get deploy "$APP" -n "$ns" -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name==\"$k\")].value}" 2>/dev/null || true)"
        if [ -n "$cur" ]; then export "$k=$cur"; echo -e "${YELLOW}  ${k}: 検出できなかったため、現行の値を引き継ぎます${RESET}"; fi
    done
    if [ -z "${OIDC_ISSUER:-}" ]; then
        kh="$(oc get route -n keycloak -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)"
        [ -z "$kh" ] || export OIDC_ISSUER="https://${kh}/realms/${KEYCLOAK_REALM:-ai-agent}"
    fi
    if [ -z "${ORCHESTRATOR_URL:-}" ]; then
        oh="$(oc get route ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE:-ai-agent-platform}" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
        [ -z "$oh" ] || export ORCHESTRATOR_URL="https://${oh}"
    fi
    [ -n "${AUTH_ENFORCE:-}" ] || export AUTH_ENFORCE=true
}

discover_live_env() {
    local ns="$1" s var kc host flink="" apic="" first_flink="" first_apic="" lake="" trino="" minio="" first_lake="" first_trino="" first_minio="" tok_url="" tok_cid="" sk_ui="" kcons="" slake="" strino="" sminio=""
    for s in A B C; do
        var="SITE_KUBECONFIG_$s"; kc="${!var:-}"
        [ -n "$kc" ] && [ -f "$kc" ] || continue
        local site_ns="${DEMO_NS:-quarkusdroneshop-demo}"
        if [ "${TOPOLOGY:-multi}" = single ]; then site_ns="$(demo_ns_of "$s")"; ROUTE_NS="$site_ns"; fi
        [ "${DATAMESH_CREATE_ROUTES:-1}" = 0 ] || _ensure_routes "$kc"
        local h
        h="$(_route_host "$kc" dataproducts-lakekeeper-ui || true)"; [ -z "$h" ] || { lake="${lake:+$lake,}https://$h"; first_lake="${first_lake:-https://$h}"; }
        h="$(_route_host "$kc" dataproducts-trino || true)";         [ -z "$h" ] || { trino="${trino:+$trino,}https://$h"; first_trino="${first_trino:-https://$h}"; }
        h="$(_route_host "$kc" dataproducts-minio || true)";         [ -z "$h" ] || minio="${minio:+$minio,}https://$h"
        h="$(_route_host "$kc" dataproducts-minio-console || true)"; [ -z "$h" ] || first_minio="${first_minio:-https://$h}"
        # Trino の OIDC (サービスアカウント): サイトの Keycloak のトークン URL とクライアント ID (サイトの順にカンマ区切り)
        h="$(ROUTE_NS="" _route_host "$kc" keycloak || true)"   # Keycloak は、サイトの Namespace の外
        if [ -n "$h" ]; then
            tok_url="${tok_url:+$tok_url,}https://$h/realms/${TRINO_KC_REALM:-sso}/protocol/openid-connect/token"
            tok_cid="${tok_cid:+$tok_cid,}${TRINO_KC_CLIENT:-datamesh-console-trino}"
        fi
        # Skupper コンソール (Network Observer) は、最初のサイトのものを使う
        h="$(ROUTE_NS="" _route_host "$kc" skupper-network-observer || true)"; [ -z "$h" ] || sk_ui="${sk_ui:-https://$h}"
        host="$(_route_host "$kc" dataproducts-flink-console || true)"
        if [ -n "$host" ]; then flink="${flink:+$flink,}https://$host"; first_flink="${first_flink:-https://$host}"; fi
        host="$(_site_get "$kc" get ingress $(_scope) -o jsonpath='{range .items[*]}{.spec.rules[0].host}{"\n"}{end}' | grep apicurioregistry | head -1 || true)"
        [ -n "$host" ] || host="$(_route_host "$kc" droneshop-apicurioregistry-kafkasql || true)"
        if [ -n "$host" ]; then apic="${apic:+$apic,}http://$host"; first_apic="${first_apic:-http://$host}"; export "SITE_${s}_REGISTRY=http://$host"; fi
        # コード例・ライブサンプリング用: サイトの Kafka 外部リスナー (認証なし)
        local kb
        kb="$(_site_get "$kc" -n "$site_ns" get kafka shop-cluster -o jsonpath='{.status.listeners[?(@.name=="external")].bootstrapServers}' || true)"
        # 1 クラスタ構成は Console も同じクラスタにあるので、外部リスナーが無ければクラスタ内の Service を使う
        [ -n "$kb" ] || [ -z "$ROUTE_NS" ] || kb="shop-cluster-kafka-bootstrap.${site_ns}.svc:9092"
        [ -z "$kb" ] || export "SITE_${s}_BOOTSTRAP=$kb"
        # 1 クラスタ構成は Skupper が無いので、各サイトの Namespace の Service を直接指す
        if [ "${TOPOLOGY:-multi}" = single ]; then
            _console_api_service "$kc" "$site_ns"
            kcons="${kcons:+$kcons,}$(printf %s "$s" | tr ABC abc)site=http://shop-console-console-api.${site_ns}.svc:8080"
            slake="${slake:+$slake,}http://dataproducts-lakekeeper.${site_ns}.svc.cluster.local:8181"
            strino="${strino:+$strino,}http://trino.${site_ns}.svc.cluster.local:8080"
            sminio="${sminio:+$sminio,}http://dataproducts-minio.${site_ns}.svc.cluster.local:9000"
        fi
    done
    ROUTE_NS=""
    [ -n "${KAFKA_CONSOLE_URL:-}" ] || { [ -z "$kcons" ] || export KAFKA_CONSOLE_URL="$kcons"; }
    [ -n "${LAKEKEEPER_URL:-}" ] || { [ -z "$slake" ] || export LAKEKEEPER_URL="$slake"; }
    [ -n "${TRINO_URL:-}" ] || { [ -z "$strino" ] || export TRINO_URL="$strino"; }
    [ -n "${MINIO_URL:-}" ] || { [ -z "$sminio" ] || export MINIO_URL="$sminio"; }
    if [ -z "$flink" ]; then   # サイトの kubeconfig が無い: このクラスタの Route / Service を探す
        host="$(_route_host "" dataproducts-flink-console)"
        if [ -n "$host" ]; then flink="https://$host"; first_flink="$flink"
        else
            local svcns; svcns="$(oc get svc -A --no-headers 2>/dev/null | awk '$2=="dataproducts-flink-rest"{if(!f)f=$1} END{print f}')"
            [ -n "$svcns" ] && flink="http://dataproducts-flink-rest.${svcns}.svc.cluster.local:8081"
        fi
    fi
    if [ -z "$apic" ]; then
        local asvc; asvc="$(oc get svc -A --no-headers 2>/dev/null | awk '$2=="droneshop-apicurioregistry-kafkasql-service"{if(!f)f=$1} END{print f}')"
        [ -n "$asvc" ] && apic="http://droneshop-apicurioregistry-kafkasql-service.${asvc}.svc.cluster.local:8080"
    fi
    local svc; for svc in "LAKEKEEPER_URL:dataproducts-lakekeeper:8181" "TRINO_URL:trino:8080" "MINIO_URL:dataproducts-minio:9000"; do
        # 1 つの local に並べると、bash 5 (Linux) は、同じ行の rest を、代入の前に展開して、set -u で止まる (bash 3.2 は、順に代入する)
        local k rest n port sn
        k="${svc%%:*}"; rest="${svc#*:}"; n="${rest%%:*}"; port="${rest##*:}"
        [ -z "${!k:-}" ] || continue
        sn="$(oc get svc -A --no-headers 2>/dev/null | awk -v n="$n" '$2==n{if(!f)f=$1} END{print f}')"
        [ -n "$sn" ] && export "$k=http://${n}.${sn}.svc.cluster.local:${port}"
    done
    [ -n "${LAKEKEEPER_URL:-}" ] || { [ -z "$lake" ] || export LAKEKEEPER_URL="$lake"; }
    [ -n "${TRINO_URL:-}" ] || { [ -z "$trino" ] || export TRINO_URL="$trino"; }
    [ -n "${MINIO_URL:-}" ] || { [ -z "$minio" ] || export MINIO_URL="$minio"; }
    [ -n "${LAKEKEEPER_UI_URL:-}" ] || { [ -z "$first_lake" ] || export LAKEKEEPER_UI_URL="$first_lake"; }
    [ -n "${TRINO_UI_URL:-}" ] || { [ -z "$first_trino" ] || export TRINO_UI_URL="$first_trino"; }
    [ -n "${MINIO_UI_URL:-}" ] || { [ -z "$first_minio" ] || export MINIO_UI_URL="$first_minio"; }
    [ -n "${FLINK_URL:-}" ] || { [ -z "$flink" ] || export FLINK_URL="$flink"; }
    [ -n "${APICURIO_URL:-}" ] || { [ -z "$apic" ] || export APICURIO_URL="$apic"; }
    [ -n "${FLINK_UI_URL:-}" ] || { [ -z "$first_flink" ] || export FLINK_UI_URL="$first_flink"; }
    [ -n "${APICURIO_UI_URL:-}" ] || { [ -z "$first_apic" ] || export APICURIO_UI_URL="$first_apic"; }
    [ -n "${TRINO_TOKEN_URL:-}" ] || { [ -z "$tok_url" ] || export TRINO_TOKEN_URL="$tok_url"; }
    [ -n "${TRINO_CLIENT_ID:-}" ] || { [ -z "$tok_cid" ] || export TRINO_CLIENT_ID="$tok_cid"; }
    [ -n "${SKUPPER_UI_URL:-}" ] || { [ -z "$sk_ui" ] || export SKUPPER_UI_URL="$sk_ui"; }
    # Console が Skupper の状態を読む場所 (DH の RHDH 側の Skupper)。サイト名は、Site CR から探す
    if [ "${TOPOLOGY:-multi}" != single ]; then
        : "${SKUPPER_NAMESPACE:=quarkusdroneshop-rhdh}"; export SKUPPER_NAMESPACE
        if [ -z "${SKUPPER_SITE:-}" ]; then
            SKUPPER_SITE="$(oc get site -n "$SKUPPER_NAMESPACE" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
            export SKUPPER_SITE="${SKUPPER_SITE:-skupper-rhdh}"
        fi
    fi
    host="$(_route_host "" backstage-developer-hub)"
    [ -z "$host" ] || [ -n "${DEVELOPERHUB_UI_URL:-}" ] || export DEVELOPERHUB_UI_URL="https://$host"
    echo -e "${GREEN}  FLINK_URL=${FLINK_URL:-(未検出)}${RESET}"
    echo -e "${GREEN}  APICURIO_URL=${APICURIO_URL:-(未検出)}${RESET}"

    # OpenMetadata の ingestion-bot JWT (admin ログインで取得)。取得できなければ Secret は作らず、画面の設定から入力
    local omh tok pw
    omh="$(_route_host "" openmetadata)"; [ -n "$omh" ] || omh="$(_route_host "" om-proxy)"
    if [ -n "$omh" ]; then
        pw="$(printf '%s' "${OM_ADMIN_PASSWORD:-admin}" | base64)"
        tok="$(python3 - "https://$omh" "${OM_ADMIN_EMAIL:-admin@open-metadata.org}" "$pw" <<'PY' 2>/dev/null || true
import json,ssl,sys,urllib.request
base,email,pw=sys.argv[1:4]
ctx=ssl.create_default_context(); ctx.check_hostname=False; ctx.verify_mode=ssl.CERT_NONE
def call(path,data=None,tok=None):
    h={"Content-Type":"application/json"}
    if tok: h["Authorization"]="Bearer "+tok
    r=urllib.request.Request(base+path,data=json.dumps(data).encode() if data else None,headers=h)
    return json.load(urllib.request.urlopen(r,timeout=30,context=ctx))
t=call("/api/v1/users/login",{"email":email,"password":pw})["accessToken"]
b=call("/api/v1/bots/name/ingestion-bot",tok=t)
print(call("/api/v1/users/auth-mechanism/"+b["botUser"]["id"],tok=t)["config"]["JWTToken"])
PY
)"
        if [ -n "$tok" ]; then
            oc create secret generic datamesh-console-om -n "$ns" --from-literal=token="$tok" --dry-run=client -o yaml | oc apply -f - >/dev/null
            echo -e "${GREEN}  OpenMetadata の ingestion-bot JWT を Secret に設定しました${RESET}"
        else
            echo -e "${YELLOW}  ⚠ OpenMetadata の JWT を取得できませんでした。画面の設定から入力してください${RESET}"
        fi
        unset tok
    fi
}

deploy() {
    echo -e "${BLUE}Datamesh Console をデプロイします (namespace: ${NS})${RESET}"
    source "${SCRIPT_DIR}/lib/node-disk-guard.sh"; node_disk_guard || exit 1   # ビルドで DiskPressure にならないか、先に確認する
    oc get project "$NS" &>/dev/null || oc new-project "$NS" >/dev/null

    local apps_domain om_url py_tag
    apps_domain="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
    om_url="${OPENMETADATA_URL:-https://openmetadata-openmetadata.${apps_domain}}"

    # Python S2I ビルダーイメージ (openshift namespace の python ImageStream の ubi9 系で最新のタグ)
    py_tag="${PYTHON_IMAGE_TAG:-$(oc get is python -n openshift -o json 2>/dev/null \
        | python3 -c 'import json,sys
d=json.load(sys.stdin)
t=[x["name"] for x in d["spec"]["tags"] if "ubi9" in x["name"] and "minimal" not in x["name"] and x["name"][0].isdigit()]
t.sort(key=lambda n:[int(p) if p.isdigit() else 0 for p in n.split("-")[0].split(".")])
print(t[-1] if t else "")' 2>/dev/null)}"
    [ -n "$py_tag" ] || { echo -e "${RED}openshift/python の ubi9 タグが見つかりません (PYTHON_IMAGE_TAG で指定可)${RESET}" >&2; exit 1; }
    echo -e "${BLUE}ビルダー: openshift/python:${py_tag}${RESET}"

    # BuildConfig (binary) と ImageStream
    oc apply -n "$NS" -f - <<EOF
apiVersion: image.openshift.io/v1
kind: ImageStream
metadata: {name: ${APP}}
---
apiVersion: build.openshift.io/v1
kind: BuildConfig
metadata: {name: ${APP}}
spec:
  source: {type: Binary}
  strategy:
    type: Source
    sourceStrategy:
      from: {kind: ImageStreamTag, name: "python:${py_tag}", namespace: openshift}
      env:
        - {name: APP_FILE, value: app.py}
        - {name: DISABLE_MIGRATE, value: "1"}
  output:
    to: {kind: ImageStreamTag, name: "${APP}:latest"}
EOF

    # ビルド用ディレクトリ (ローカルの settings.json / __pycache__ は含めない)
    # アプリ登録 API (POST /api/apps) のトークン。無ければ生成し、チャットボット側 (ai-agent-platform) にも配る
    if ! oc get secret datamesh-console-apps -n "$NS" >/dev/null 2>&1; then
        oc create secret generic datamesh-console-apps -n "$NS" --from-literal=token="$(openssl rand -hex 24)" >/dev/null
    fi
    if oc get ns ai-agent-platform >/dev/null 2>&1; then
        oc create secret generic ai-agent-console-token -n ai-agent-platform \
            --from-literal=token="$(oc get secret datamesh-console-apps -n "$NS" -o jsonpath='{.data.token}' | base64 -d)" \
            --dry-run=client -o yaml | oc apply -f - >/dev/null
    fi
    local stage; stage="$(mktemp -d -t datamesh-console.XXXXXX)"
    rsync -a --exclude settings.json --exclude __pycache__ --exclude '*.pyc' --exclude README.md "$CONSOLE_DIR"/ "$stage"/
    echo '{"om_url": "", "om_token": "", "links": {}}' > "$stage/settings.json"
    oc start-build "$APP" -n "$NS" --from-dir="$stage" --follow
    rm -rf "$stage"

    # ── ライブデータ取得先と設定の自動検出 (Route 情報から初期設定) ──
    discover_live_env "$NS"
    preserve_live_env "$NS"
    # 1 クラスタ構成は Skupper を使わない (前の配備の値を引き継がない)
    [ "${TOPOLOGY:-multi}" != single ] || unset SKUPPER_NAMESPACE SKUPPER_SITE SKUPPER_UI_URL

    # Deployment / Service / Route
    local live_env=""
    for k in SITE_A_BOOTSTRAP SITE_B_BOOTSTRAP SITE_C_BOOTSTRAP SITE_A_REGISTRY SITE_B_REGISTRY SITE_C_REGISTRY FLINK_URL APICURIO_URL LAKEKEEPER_URL TRINO_URL MINIO_URL KAFKA_BOOTSTRAP FLINK_UI_URL KAFKA_CONSOLE_URL APICURIO_UI_URL LAKEKEEPER_UI_URL MINIO_UI_URL TRINO_UI_URL DEVELOPERHUB_UI_URL SKUPPER_NAMESPACE SKUPPER_SITE SKUPPER_UI_URL TRINO_TOKEN_URL TRINO_CLIENT_ID; do
        if [ -n "${!k:-}" ]; then live_env="${live_env}
            - {name: ${k}, value: \"${!k}\"}"; fi
    done
    # Console が Skupper の Site を読む権限 (SKUPPER_NAMESPACE の namespace が無ければ、飛ばす)
    # oc apply は、前の配備で入った環境変数を消さないので、1 クラスタ構成では Skupper の値を外す
    [ "${TOPOLOGY:-multi}" != single ] || ! oc get deploy "$APP" -n "$NS" >/dev/null 2>&1 \
        || oc set env deploy/"$APP" -n "$NS" SKUPPER_NAMESPACE- SKUPPER_SITE- SKUPPER_UI_URL- >/dev/null
    if [ -n "${SKUPPER_NAMESPACE:-}" ] && oc get ns "$SKUPPER_NAMESPACE" >/dev/null 2>&1; then
        oc apply -n "$SKUPPER_NAMESPACE" -f - <<EOF >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: datamesh-console-skupper-read}
rules:
  - {apiGroups: [skupper.io], resources: [sites], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: datamesh-console-skupper-read}
subjects: [{kind: ServiceAccount, name: default, namespace: ${NS}}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: datamesh-console-skupper-read}
EOF
    fi
    # 実行時に登録したアプリ (POST /api/apps) を Pod 再起動後も残すための PVC
    # 容量は datamesh-console/deploy/pvc.yaml (1Gi) に合わせる。作成後は小さくできないため、
    # 要求を小さくすると、既にある PVC への oc apply が拒否され、以降の適用が止まる。
    # 既にある PVC は、変更しない (無いときだけ作る)。
    if ! oc get pvc "${APP}-data" -n "$NS" >/dev/null 2>&1; then
        oc apply -n "$NS" -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: ${APP}-data}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
EOF
        console_restore_mark "$NS" "${APP}-data"   # 新しい PVC だけ、バックアップから戻す
    fi
    oc apply -n "$NS" -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${APP}
  annotations:
    image.openshift.io/triggers: '[{"from":{"kind":"ImageStreamTag","name":"${APP}:latest"},"fieldPath":"spec.template.spec.containers[?(@.name==\"${APP}\")].image"}]'
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: ${APP}}}
  template:
    metadata: {labels: {app: ${APP}}}
    spec:
      containers:
        - name: ${APP}
          image: image-registry.openshift-image-registry.svc:5000/${NS}/${APP}:latest
          ports: [{containerPort: 8080}]
          env:
            - {name: HOST, value: "0.0.0.0"}
            - {name: PORT, value: "8080"}
            - {name: SETTINGS_FILE, value: /tmp/settings.json}
            - {name: OPENMETADATA_URL, value: "${om_url}"}
            - name: OPENMETADATA_TOKEN
              valueFrom: {secretKeyRef: {name: datamesh-console-om, key: token, optional: true}}
            - {name: APPS_FILE, value: /data/extra-apps.json}
            - {name: TOPICS_FILE, value: /data/extra-topics.json}
            # 承認 (POST /api/proposals/*/approve|reject) の認証: Keycloak の署名付きトークン + ロール。
            # AUTH_ENFORCE=false にすると警告を出すだけで通す (移行期間用)。既定は true。既存値は再デプロイでも保たれる。
            - {name: OIDC_ISSUER, value: "${OIDC_ISSUER:-}"}
            - {name: OIDC_ALLOWED_CLIENTS, value: "datamesh-console,chat-ui"}
            - {name: APPROVER_ROLES, value: admin}
            - {name: AUTH_ENFORCE, value: "${AUTH_ENFORCE:-true}"}
            # トピック追加/削除の承認時に、登録を依頼する orchestrator
            - {name: ORCHESTRATOR_URL, value: "${ORCHESTRATOR_URL:-}"}
            - name: APPS_API_TOKEN
              valueFrom: {secretKeyRef: {name: datamesh-console-apps, key: token, optional: true}}
            - name: TRINO_CLIENT_SECRET
              valueFrom: {secretKeyRef: {name: datamesh-console-trino-auth, key: TRINO_CLIENT_SECRET, optional: true}}${live_env}
          volumeMounts:
            - {name: data, mountPath: /data}
          readinessProbe: {httpGet: {path: /, port: 8080}, initialDelaySeconds: 3, periodSeconds: 10}
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 384Mi}}
      volumes:
        - name: data
          persistentVolumeClaim: {claimName: ${APP}-data}
---
apiVersion: v1
kind: Service
metadata: {name: ${APP}}
spec:
  selector: {app: ${APP}}
  ports: [{name: http, port: 8080, targetPort: 8080}]
---
apiVersion: route.openshift.io/v1
kind: Route
metadata: {name: ${APP}}
spec:
  to: {kind: Service, name: ${APP}}
  port: {targetPort: http}
  tls: {termination: edge, insecureEdgeTerminationPolicy: Redirect}
EOF
    oc rollout status deployment/"$APP" -n "$NS" --timeout=180s
    console_auto_restore "$NS" "${APP}-data"
    status
}

status() {
    local host
    host="$(oc get route "$APP" -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    if [ -n "$host" ]; then
        echo -e "${GREEN}Datamesh Console:  https://${host}/console${RESET}"
        echo -e "${GREEN}OpsManager:        https://${host}/opsmanager${RESET}"
    else
        echo -e "${YELLOW}Route が見つかりません (未デプロイ?)${RESET}"
    fi
}

cleanup() {
    echo -e "${BLUE}Datamesh Console を削除します (namespace: ${NS})${RESET}"
    oc delete project "$NS" --ignore-not-found=true
}

case "$1" in
    deploy)  deploy ;;
    status)  status ;;
    cleanup) cleanup ;;
esac
