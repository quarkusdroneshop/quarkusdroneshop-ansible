#!/bin/bash
# =============================================================================
# Script Name: connectivitylink.sh
# Description: Red Hat Connectivity Link (rhcl-operator) を MCP Gateway として
#              セットアップ・デプロイする。サイト(クラスタ)ごとに論理的に
#              まとまった MCP サーバー群の手前に Gateway/HTTPRoute/AuthPolicy/
#              RateLimitPolicy を適用する。
# Author: Noriaki Mushino
# Date Created: 2026-07-17
# Last Modified: 2026-07-17
# Version: 1.0
#
# Usage:
#   ./script/connectivitylink.sh setup     - rhcl-operator の確認と Kuadrant の起動 (Operator は Ansible が入れる)
#   ./script/connectivitylink.sh deploy    - Gateway/HTTPRoute/AuthPolicy/RateLimitPolicy デプロイ
#   ./script/connectivitylink.sh agent     - (DH) orchestrator API を Gateway 配下に置く (agent-gateway)
#   ./script/connectivitylink.sh status    - MCP Gateway ステータス確認
#   ./script/connectivitylink.sh cleanup   - MCP Gateway 関連リソースの削除
#
# Prerequisites:
#   - OpenShift CLI (oc) is installed and configured
#   - figlet is installed and configured
#   - User is logged into OpenShift
#   - OCP の Gateway API ネイティブサポート
#     (GatewayClass controllerName: openshift.io/gateway-controller/v1) を前提とする。
#     Istio/OSSM の個別インストールは不要。
#   - keycloak namespace に Keycloak (realm: drone-platform) がデプロイ済みであること
#
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
NAMESPACE="connectivitylink"
# mcp-server 本体(HTTPRoute の backendRef 先)は datamesh-ai-agent-platform の
# kustomize base (business-api と同じ) が対象とする ai-agent-platform
# namespace にデプロイされる。Gateway とは別 namespace のため、
# ReferenceGrant によるクロス namespace backendRef 許可が必要。
APP_NAMESPACE="ai-agent-platform"
# ドメインサービス(counter/web/qdca10/qdca10pro/inventory/homeoffice-backend 等)の
# REST/GraphQL API 本体がデプロイされる namespace。サイト(A/B/C)ごとに稼働している
# サービスは異なるが、namespace 名自体はどのサイトも同じ。
DOMAIN_APP_NAMESPACE="quarkusdroneshop-demo"

RED="\033[31m"
GREEN="\033[32m"
BLUE="\033[34m"
YELLOW="\033[33m"
RESET="\033[0m"

usage() {
    echo -e "${YELLOW}使用方法:${RESET}"
    echo "  $0 setup                  rhcl-operator の確認と Kuadrant の起動 (Operator は Ansible が入れる)"
    echo "  $0 deploy                 Gateway/HTTPRoute/AuthPolicy/RateLimitPolicy デプロイ"
    echo "  $0 agent                  (DH) orchestrator API を Gateway 配下に置く"
    echo "  $0 status                 MCP Gateway ステータス確認"
    echo "  $0 cleanup                MCP Gateway 関連リソースの削除"
}

# =============================================================================
# Step 1: コマンド検証（無効なら即終了）
# =============================================================================

case "${1:-}" in
    setup|deploy|agent|status|cleanup) ;;
    *)
        echo -e "${RED}無効なコマンドです: ${1:-}${RESET}"
        usage; exit 1
        ;;
esac

# =============================================================================
# Step 2: ロゴ表示・OCP 接続確認
# =============================================================================

figlet "droneshop" 2>/dev/null || echo "=== droneshop ==="

oc status
oc version

if ! oc whoami &>/dev/null; then
    echo -e "${RED}OpenShift にログインしていません。まず 'oc login' を実行してください。${RESET}" >&2
    exit 1
fi
echo "OpenShift にログイン済み: $(oc whoami)"
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard

DOMAIN_NAME=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' | cut -d'.' -f2-)

setup() {
    oc new-project "$NAMESPACE"
    oc project "$NAMESPACE"

    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    if ! oc get crd authpolicies.kuadrant.io &>/dev/null; then
        echo -e "${RED}  Connectivity Link (rhcl-operator) が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}"
        exit 1
    fi
    echo -e "${GREEN}  → Connectivity Link Operator を確認しました ✓${RESET}"

    # kuadrant-operator は AuthPolicy/RateLimitPolicy を Accepted にはするが、
    # この Kuadrant CR (Authorino/Limitador を実際に起動するトップレベルリソース) が
    # 無いといつまでも Enforced=False (MissingResource: kuadrant is not installed) のまま。
    echo -e "${BLUE}Kuadrant 本体(Authorino/Limitador)を起動中...${RESET}"
    oc apply -f "$REPO_ROOT/openshift/kuadrant.yaml"

    echo -e "${BLUE}Kuadrant の準備を待っています...${RESET}"
    until [ "$(oc get kuadrant kuadrant -n openshift-operators -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "True" ]; do
        sleep 10
    done
    echo -e "${GREEN}  → Kuadrant Ready${RESET}"
}

deploy() {
    oc project "$NAMESPACE"

    local keycloak_host
    keycloak_host=$(oc get route keycloak -n keycloak -o jsonpath='{.spec.host}' 2>/dev/null)
    if [ -z "$keycloak_host" ]; then
        echo -e "${RED}  keycloak namespace の Route 'keycloak' が見つかりません。先に Keycloak をデプロイしてください。${RESET}"
        exit 1
    fi
    echo -e "${GREEN}  Keycloak Host: ${keycloak_host}${RESET}"
    echo -e "${GREEN}  Cluster Domain: ${DOMAIN_NAME}${RESET}"

    echo -e "${BLUE}MCP Gateway (GatewayClass/Gateway) を適用中...${RESET}"
    sed -e "s/__DOMAIN_NAME__/${DOMAIN_NAME}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" \
        "$REPO_ROOT/openshift/mcp-gateway.yaml" | oc apply -f -

    echo -e "${YELLOW}  ※ Gateway の TLS には Secret 'mcp-gateway-tls' (namespace: $NAMESPACE) が必要です。${RESET}"
    echo -e "${YELLOW}    未作成の場合は事前に certificate/Secret を用意してください (例: cert-manager 等)。${RESET}"

    # mcp-server (AI Agent Platform) はオプションのコンポーネントで、全サイトに
    # デプロイされるとは限らない。無い場合はこの部分だけスキップし、Gateway 本体
    # (AuthPolicy/RateLimitPolicy によるガードレールと、ドメインサービス API の
    # HTTPRoute)は全サイト共通で適用を続ける。
    if oc get namespace "$APP_NAMESPACE" &>/dev/null; then
        echo -e "${BLUE}MCP HTTPRoute を適用中...${RESET}"
        sed -e "s/__DOMAIN_NAME__/${DOMAIN_NAME}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${APP_NAMESPACE}/g" \
            "$REPO_ROOT/openshift/mcp-httproute.yaml" | oc apply -f -

        echo -e "${BLUE}ReferenceGrant (${APP_NAMESPACE} 側でクロス namespace backendRef を許可) を適用中...${RESET}"
        sed -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${APP_NAMESPACE}/g" \
            "$REPO_ROOT/openshift/mcp-httproute-referencegrant.yaml" | oc apply -f -
    else
        echo -e "${YELLOW}  namespace '$APP_NAMESPACE' が見つからないため、mcp-server の HTTPRoute はスキップします。${RESET}"
    fi

    echo -e "${BLUE}AuthPolicy (Keycloak OIDC) を適用中...${RESET}"
    sed -e "s/__KEYCLOAK_HOST__/${keycloak_host}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" \
        "$REPO_ROOT/openshift/mcp-gateway-authpolicy.yaml" | oc apply -f -

    echo -e "${BLUE}RateLimitPolicy を適用中...${RESET}"
    sed "s/__NAMESPACE__/${NAMESPACE}/g" "$REPO_ROOT/openshift/mcp-gateway-ratelimitpolicy.yaml" | oc apply -f -

    echo -e "${GREEN}MCP Gateway のデプロイが完了しました。${RESET}"

    # ── ここから REST/GraphQL API 連携 (api.<domain> 経由) ──
    if ! oc get namespace "$DOMAIN_APP_NAMESPACE" &>/dev/null; then
        echo -e "${YELLOW}  namespace '$DOMAIN_APP_NAMESPACE' が見つからないため、ドメインサービス API の HTTPRoute はスキップします。${RESET}"
        return 0
    fi

    echo -e "${BLUE}ReferenceGrant (${DOMAIN_APP_NAMESPACE} 側でクロス namespace backendRef を許可) を適用中...${RESET}"
    sed -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${DOMAIN_APP_NAMESPACE}/g" \
        "$REPO_ROOT/openshift/mcp-httproute-referencegrant.yaml" | oc apply -f -

    # サイト(A/B/C)によって稼働しているドメインサービスは異なる。存在しない
    # Service を backendRef にする HTTPRoute は Accepted=True/ResolvedRefs=False の
    # まま無害に残るだけなので、3サイト分すべて適用してよい。
    echo -e "${BLUE}ドメインサービス API の HTTPRoute (Aサイト: web/counter) を適用中...${RESET}"
    sed -e "s/__DOMAIN_NAME__/${DOMAIN_NAME}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${DOMAIN_APP_NAMESPACE}/g" \
        "$REPO_ROOT/openshift/api-httproutes-asite.yaml" | oc apply -f -

    echo -e "${BLUE}ドメインサービス API の HTTPRoute (Bサイト: qdca10/qdca10pro/inventory) を適用中...${RESET}"
    sed -e "s/__DOMAIN_NAME__/${DOMAIN_NAME}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${DOMAIN_APP_NAMESPACE}/g" \
        "$REPO_ROOT/openshift/api-httproutes-bsite.yaml" | oc apply -f -

    echo -e "${BLUE}ドメインサービス API の HTTPRoute (Cサイト: homeoffice GraphQL) を適用中...${RESET}"
    sed -e "s/__DOMAIN_NAME__/${DOMAIN_NAME}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" -e "s/__APP_NAMESPACE__/${DOMAIN_APP_NAMESPACE}/g" \
        "$REPO_ROOT/openshift/api-httproutes-csite.yaml" | oc apply -f -

    echo -e "${GREEN}ドメインサービス API の HTTPRoute 適用が完了しました。${RESET}"
}

# DH: orchestrator API (agent-api.<domain>) を Connectivity Link の Gateway 配下に置く。
# 前提: setup 済み (Kuadrant Ready)、Keycloak (realm ai-agent)、ai-agent-platform の orchestrator。
# TLS: Secret agent-gateway-tls (namespace: connectivitylink) が必要。無ければ
#   COPY_DEFAULT_CERT=1 でデフォルトのワイルドカード証明書 (openshift-ingress) をコピーして使う
#   (秘密鍵を複製するため、明示したときだけ)。
agent() {
    oc get namespace "$NAMESPACE" &>/dev/null || oc new-project "$NAMESPACE"
    oc project "$NAMESPACE" >/dev/null
    local keycloak_host
    keycloak_host=$(oc get route keycloak -n keycloak -o jsonpath='{.spec.host}' 2>/dev/null)
    [ -n "$keycloak_host" ] || { echo -e "${RED}  keycloak の Route が見つかりません${RESET}"; exit 1; }
    oc get crd authpolicies.kuadrant.io &>/dev/null || { echo -e "${RED}  Connectivity Link が未導入です。先に setup を実行してください${RESET}"; exit 1; }

    if ! oc get secret agent-gateway-tls -n "$NAMESPACE" &>/dev/null; then
        if [ "${COPY_DEFAULT_CERT:-0}" = 1 ]; then
            local sec
            sec="$(oc get ingresscontroller default -n openshift-ingress-operator -o jsonpath='{.spec.defaultCertificate.name}' 2>/dev/null)"
            sec="${sec:-router-certs-default}"
            echo -e "${YELLOW}  デフォルトの証明書 (${sec}) を agent-gateway-tls にコピーします${RESET}"
            oc get secret "$sec" -n openshift-ingress -o json | python3 -c '
import json,sys
d=json.load(sys.stdin)
print(json.dumps({"apiVersion":"v1","kind":"Secret","type":"kubernetes.io/tls","metadata":{"name":"agent-gateway-tls","namespace":"'"$NAMESPACE"'"},"data":{"tls.crt":d["data"]["tls.crt"],"tls.key":d["data"]["tls.key"]}}))' | oc apply -f -
        else
            echo -e "${RED}  Secret agent-gateway-tls が無いため中止します。用意するか COPY_DEFAULT_CERT=1 を付けてください${RESET}"; exit 1
        fi
    fi
    if ! oc get gatewayclass openshift-gateway &>/dev/null; then
        printf '%s\n' 'apiVersion: gateway.networking.k8s.io/v1' 'kind: GatewayClass' 'metadata: {name: openshift-gateway}' \
            'spec: {controllerName: openshift.io/gateway-controller/v1}' | oc apply -f -
    fi
    echo -e "${BLUE}agent-gateway / HTTPRoute / AuthPolicy を適用中...${RESET}"
    # ホスト名は apps ドメイン (*.apps.<cluster>) の下に置く。デフォルトのワイルドカード証明書と DNS の
    # ワイルドカードが、このドメインを前提にしているため。DOMAIN_NAME は apps. を落とした値なので使わない。
    local apps_domain
    apps_domain="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
    sed -e "s/__DOMAIN_NAME__/${apps_domain}/g" -e "s/__NAMESPACE__/${NAMESPACE}/g" \
        -e "s/__APP_NAMESPACE__/${AI_AGENT_NAMESPACE:-ai-agent-platform}/g" -e "s/__KEYCLOAK_HOST__/${keycloak_host}/g" \
        "$REPO_ROOT/openshift/agent-gateway.yaml" | oc apply -f -
    # Gateway は専用の LoadBalancer を持つため、ワイルドカード DNS (ルーター宛) ではなく、
    # このホスト名だけを Gateway の ELB に向ける DNSRecord が必要 (openshift-ingress の DNS operator が Route53 に反映)。
    local elb
    until elb="$(oc get gateway agent-gateway -n "$NAMESPACE" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)"; [ -n "$elb" ]; do sleep 5; done
    oc apply -f - <<EOF
apiVersion: ingress.operator.openshift.io/v1
kind: DNSRecord
metadata:
  name: agent-gateway-agent-api
  namespace: openshift-ingress
  labels: {app: agent-gateway, managed-by: connectivitylink.sh}
spec:
  dnsName: agent-api.${apps_domain}.
  recordType: CNAME
  recordTTL: 30
  dnsManagementPolicy: Managed
  targets: ["${elb}"]
EOF
    echo -e "${GREEN}  → https://agent-api.${apps_domain} (切替前に status と curl で確認すること)${RESET}"
}

status() {
    oc get kuadrant kuadrant -n openshift-operators
    oc get gatewayclass openshift-gateway
    oc get gateway mcp-gateway -n "$NAMESPACE"
    oc get gateway agent-gateway -n "$NAMESPACE" 2>/dev/null || true
    oc get httproute -n "$NAMESPACE"
    oc get authpolicy mcp-gateway-auth -n "$NAMESPACE"
    oc get ratelimitpolicy mcp-gateway-ratelimit -n "$NAMESPACE"
}

cleanup() {
    oc delete ratelimitpolicy mcp-gateway-ratelimit -n "$NAMESPACE" --ignore-not-found=true
    oc delete authpolicy mcp-gateway-auth -n "$NAMESPACE" --ignore-not-found=true
    oc delete httproute mcp-server api-web api-counter api-qdca10 api-qdca10pro api-inventory api-homeoffice-graphql -n "$NAMESPACE" --ignore-not-found=true
    oc delete gateway mcp-gateway agent-gateway -n "$NAMESPACE" --ignore-not-found=true
    oc delete httproute orchestrator -n "$NAMESPACE" --ignore-not-found=true
    oc delete authpolicy orchestrator-auth -n "$NAMESPACE" --ignore-not-found=true
    oc delete ratelimitpolicy orchestrator-ratelimit -n "$NAMESPACE" --ignore-not-found=true
    oc delete dnsrecord agent-gateway-agent-api -n openshift-ingress --ignore-not-found=true
    oc delete referencegrant agent-gateway-to-orchestrator -n "${AI_AGENT_NAMESPACE:-ai-agent-platform}" --ignore-not-found=true
    oc delete gatewayclass openshift-gateway --ignore-not-found=true
    oc delete referencegrant mcp-gateway-to-app-services -n "$APP_NAMESPACE" --ignore-not-found=true
    oc delete referencegrant mcp-gateway-to-app-services -n "$DOMAIN_APP_NAMESPACE" --ignore-not-found=true
    echo -e "${GREEN}MCP Gateway 関連リソースを削除しました(rhcl-operator 本体は削除していません)。${RESET}"
}

# =============================================================================
# Step 3: ディスパッチ
# =============================================================================

case "$1" in
    setup)   setup   ;;
    deploy)  deploy  ;;
    agent)   agent   ;;
    status)  status  ;;
    cleanup) cleanup ;;
esac
