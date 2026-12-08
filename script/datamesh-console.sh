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
#                            ライブデータ取得先。1 つも無いときは画面はモックデータで動く。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONSOLE_DIR="${DATAMESH_CONSOLE_DIR:-$REPO_ROOT/../datamesh-console}"
NS="${DATAMESH_CONSOLE_NS:-datamesh-console}"
APP="datamesh-console"

RED="\033[31m"; GREEN="\033[32m"; BLUE="\033[34m"; YELLOW="\033[33m"; RESET="\033[0m"

usage() {
    echo "使用方法: $0 {deploy|status|cleanup}"
}
case "${1:-}" in deploy|status|cleanup) ;; *) usage; exit 1 ;; esac

oc whoami &>/dev/null || { echo -e "${RED}OpenShift にログインしていません${RESET}" >&2; exit 1; }
[ -f "$CONSOLE_DIR/app.py" ] || { echo -e "${RED}${CONSOLE_DIR}/app.py が見つかりません${RESET}" >&2; exit 1; }

deploy() {
    echo -e "${BLUE}Datamesh Console をデプロイします (namespace: ${NS})${RESET}"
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
    local stage; stage="$(mktemp -d -t datamesh-console.XXXXXX)"
    rsync -a --exclude settings.json --exclude __pycache__ --exclude '*.pyc' --exclude README.md "$CONSOLE_DIR"/ "$stage"/
    echo '{"om_url": "", "om_token": "", "links": {}}' > "$stage/settings.json"
    oc start-build "$APP" -n "$NS" --from-dir="$stage" --follow
    rm -rf "$stage"

    # Deployment / Service / Route
    local live_env=""
    for k in FLINK_URL APICURIO_URL LAKEKEEPER_URL TRINO_URL KAFKA_BOOTSTRAP; do
        [ -n "${!k:-}" ] && live_env="${live_env}
        - {name: ${k}, value: \"${!k}\"}"
    done
    oc apply -n "$NS" -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${APP}
  annotations:
    image.openshift.io/triggers: '[{"from":{"kind":"ImageStreamTag","name":"${APP}:latest"},"fieldPath":"spec.template.spec.containers[?(@.name==\"${APP}\")].image"}]'
spec:
  replicas: 1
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
            - {name: OPENMETADATA_URL, value: "${om_url}"}${live_env}
          readinessProbe: {httpGet: {path: /, port: 8080}, initialDelaySeconds: 3, periodSeconds: 10}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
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
