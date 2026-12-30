#!/bin/bash
# =============================================================================
# Script Name: aiagent.sh
# Description: Datamesh AI Agent Platform を OpenShift AI 上にデプロイする
# Author: Noriaki Mushino
# Date Created: 2026-06-26
# Last Modified: 2026-07-18
# Version: 1.1
#
# Usage:
#   ./script/aiagent.sh setup           - OpenShift AI Operator / 前提ミドルをインストール
#   ./script/aiagent.sh deploy          - AI Agent Platform をデプロイ (dev overlay)
#   ./script/aiagent.sh deploy-prod     - AI Agent Platform を本番デプロイ (prod overlay)
#   ./script/aiagent.sh deploy-latest   - ai-agent-cicd パイプラインの最新ビルドイメージのみ反映
#   ./script/aiagent.sh vllm            - vLLM モデルサービングをデプロイ
#   ./script/aiagent.sh keycloak        - Keycloak レルム/クライアント/初期ユーザーの作成
#   ./script/aiagent.sh mm2-tokens      - A/B/CサイトのKafka書き込み用トークンを設定 (kubeconfig があれば、パスワード入力なし)
#   ./script/aiagent.sh status          - 全コンポーネントの状態確認
#   ./script/aiagent.sh logs            - AI Agent の最新ログを表示
#   ./script/aiagent.sh cleanup         - AI Agent Platform を削除
#
# Prerequisites:
#   - OpenShift CLI (oc) が インストール・ログイン済み
#   - helm がインストール済み
#   - git がインストール済み
#   - figlet がインストール済み
#   - MacOS または Linux で動作確認済み
#
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 非対話実行用ヘルパー (ASSUME_YES=1 等で read をスキップ)
source "${SCRIPT_DIR}/lib/noninteractive.sh"
source "${SCRIPT_DIR}/lib/scaffolder-secret.sh"

# ─── 定数 ──────────────────────────────────────────────────────────────────────
AI_AGENT_NAMESPACE="ai-agent-platform"
RHOAI_NAMESPACE="redhat-ods-operator"
MODEL_NAMESPACE="ai-model-serving"
CICD_NAMESPACE="ai-agent-cicd"

PLATFORM_REPO="https://github.com/nmushino/datamesh-ai-agent-platform.git"
PLATFORM_DIR="${SCRIPT_DIR}/tmp-datamesh-ai-agent-platform"
# ローカルに datamesh-ai-agent-platform があればそれを使う (GitHub の古い版に戻らないよう
# USE_GITHUB_REPO=1 のときだけクローンを使う)
USING_LOCAL=0
_local_platform="$(cd "${LOCAL_PLATFORM_DIR:-${SCRIPT_DIR}/../../datamesh-ai-agent-platform}" 2>/dev/null && pwd || true)"
if [ "${USE_GITHUB_REPO:-0}" != 1 ] && [ -n "${_local_platform}" ] && [ -f "${_local_platform}/agent/orchestrator/Dockerfile" ]; then
    PLATFORM_DIR="${_local_platform}"; USING_LOCAL=1
fi

# vLLM モデル設定 (環境変数で上書き可能)
MODEL_NAME="${VLLM_MODEL_NAME:-Qwen/Qwen3-8B}"
MODEL_DISPLAY_NAME="${VLLM_MODEL_DISPLAY_NAME:-qwen3-8b}"

# ─── カラー定義 ────────────────────────────────────────────────────────────────
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"

usage() {
    echo -e "${YELLOW}使用方法:${RESET}"
    echo "  $0 setup         OpenShift AI / Streams for Apache Kafka / Tekton Operator をインストール"
    echo "  $0 gemma         普段使いの小型モデル (Gemma 4 E2B、CPU) をデプロイ"
    echo "  $0 vllm          vLLM モデルサービングをデプロイ (${MODEL_NAME})"
    echo "  $0 build-agent   ローカルの datamesh-ai-agent-platform から orchestrator イメージを OpenShift 上でビルドして反映"
    echo "                    (LLM_API_BASE_URL/LLM_MODEL/LLM_API_KEY を指定すると外部 LLM API (DeepSeek 等) を使う)"
    echo "  $0 keycloak      Keycloak レルム/クライアント(business-api, datamesh-console / chat-ui=Datamesh Console のログイン用)/初期ユーザーの作成 (べき等)"
    echo "  $0 mm2-tokens    A/B/CサイトのKafka書き込み用トークンを ai-agent-platform に反映 (サイトの kubeconfig があれば自動。無いサイトだけ対話入力)"
    echo "  $0 deploy        AI Agent Platform を dev 環境にデプロイ"
    echo "  $0 deploy-prod   AI Agent Platform を prod 環境にデプロイ (確認あり)"
    echo "  $0 deploy-latest ai-agent-cicd パイプラインの最新ビルドイメージのみを反映"
    echo "  $0 status        全コンポーネントの状態と URL を表示"
    echo "  $0 logs [n]      AI Agent のログを表示 (デフォルト 100 行)"
    echo "  $0 cleanup       AI Agent Platform を削除"
}

# =============================================================================
# Step 1: コマンド検証（無効なら即終了）
# =============================================================================

case "${1:-}" in
    setup|vllm|gemma|build-agent|keycloak|mm2-tokens|deploy|deploy-prod|deploy-latest|status|logs|cleanup) ;;
    *)
        echo -e "${RED}無効なコマンドです: ${1:-（引数なし）}${RESET}"
        usage; exit 1
        ;;
esac

# =============================================================================
# Step 2: ロゴ表示・OCP 接続確認
# =============================================================================

figlet "DS AI Agent" 2>/dev/null || echo "=== Datamesh AI Agent Platform ==="
echo -e "${CYAN}Datamesh AI Agent Platform — OpenShift AI Deployment${RESET}"
echo ""

oc status
oc version

if ! oc whoami &>/dev/null; then
    echo -e "${RED}OpenShift にログインしていません。まず 'oc login' を実行してください。${RESET}" >&2
    exit 1
fi
echo "OpenShift にログイン済み: $(oc whoami)"
source "${SCRIPT_DIR}/lib/cluster-guard.sh"; cluster_guard

DOMAIN_NAME=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' | cut -d'.' -f2-)
APPS_DOMAIN="apps.${DOMAIN_NAME}"

# ─── ドメイン確認 (status / logs はスキップ) ──────────────────────────────────
if [[ "${1:-}" != "status" && "${1:-}" != "logs" ]]; then
    echo ""
    echo -e "${YELLOW}Cluster Domain : ${DOMAIN_NAME}${RESET}"
    echo -e "${YELLOW}Apps Domain    : ${APPS_DOMAIN}${RESET}"
    echo -e "-------------------------------------------"
    _ask_yes DOMAIN_CONFREM "指定されたドメインで間違いないですか？(yes/no): "
    if [ "$DOMAIN_CONFREM" != "yes" ]; then
        echo -e "${RED}処理を中断します。${RESET}"
        exit 1
    fi
fi

# ─── ユーティリティ関数 ────────────────────────────────────────────────────────

# コマンドの存在確認
_require() {
    for cmd in "$@"; do
        if ! command -v "$cmd" &>/dev/null; then
            echo -e "${RED}エラー: '$cmd' が見つかりません。インストールしてください。${RESET}" >&2
            exit 1
        fi
    done
}

# リソースの準備完了を待機 (oc wait ラッパー)
_wait_ready() {
    local kind="$1" name="$2" ns="$3" timeout="${4:-300s}"
    echo -e "${BLUE}  待機中: ${kind}/${name} in ${ns} (timeout: ${timeout})${RESET}"
    oc wait "${kind}/${name}" -n "${ns}" \
        --for=condition=Available \
        --timeout="${timeout}" 2>/dev/null \
    || oc rollout status "${kind}/${name}" -n "${ns}" --timeout="${timeout}" 2>/dev/null \
    || true
}

# Operator の CSV が Succeeded になるまで待機
# Operator が入っているかを確かめる。入れるのは Ansible (playbooks/operators.yml。droneshop.sh up の operators ステージ)。無ければ案内して失敗する
_require_operator() { # _require_operator <表示名> <CRD...>
    local name="$1"; shift
    if oc get crd "$@" >/dev/null 2>&1; then return 0; fi
    echo -e "${RED}ERROR: ${name} Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}" >&2
    return 1
}
_require_subscription() { # _require_subscription <表示名> <Subscription 名> <Namespace>
    if oc get subscription "$2" -n "$3" >/dev/null 2>&1; then return 0; fi
    echo -e "${RED}ERROR: ${1} Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}" >&2
    return 1
}

_wait_operator() {
    local ns="$1" display="$2" timeout="${3:-300}"
    echo -e "${BLUE}  Operator 起動待機中: ${display}${RESET}"
    local elapsed=0
    while [ $elapsed -lt $timeout ]; do
        local phase
        phase=$(oc get csv -n "${ns}" --no-headers 2>/dev/null \
            | grep -i "${display}" | awk '{print $NF}' | head -1 || true)
        if [ "${phase}" = "Succeeded" ]; then
            echo -e "${GREEN}  → ${display} Operator: Succeeded${RESET}"
            return 0
        fi
        sleep 10
        elapsed=$((elapsed + 10))
        echo -e "${YELLOW}  → ${phase:-待機中...} (${elapsed}s / ${timeout}s)${RESET}"
    done
    echo -e "${YELLOW}  ⚠ タイムアウト。手動で確認してください: oc get csv -n ${ns}${RESET}"
}

# リポジトリをクローン (既存なら pull)
_sync_repo() {
    if [ "${USING_LOCAL}" = 1 ]; then
        echo -e "${BLUE}  ローカルのソースを使用: ${PLATFORM_DIR}${RESET}"
        return 0
    fi
    if [ -d "${PLATFORM_DIR}/.git" ]; then
        echo -e "${BLUE}  リポジトリを更新中: ${PLATFORM_DIR}${RESET}"
        git -C "${PLATFORM_DIR}" pull --ff-only 2>/dev/null \
            || echo -e "${YELLOW}  ⚠ git pull に失敗。既存ディレクトリを使用します。${RESET}"
    else
        echo -e "${BLUE}  リポジトリをクローン中: ${PLATFORM_REPO}${RESET}"
        git clone "${PLATFORM_REPO}" "${PLATFORM_DIR}"
    fi
}

# ユーザーを (無ければ) 作り、パスワードをそろえる。provision_keycloak の base_url / keycloak_realm を使う。
# パスワードは、引数の一覧 (ps) に出ないように、標準入力で curl に渡す
_kc_ensure_user() { # ユーザー名 パスワード(空なら設定しない) 追加の属性(JSON)
    local name="$1" password="$2" extra="$3" auth uid code
    auth="Authorization: Bearer $(_kc_token)"
    _kc_user_id() { curl -sk -H "$auth" "${base_url}/${keycloak_realm}/users?username=${name}&exact=true" | python3 -c 'import sys,json; u=json.load(sys.stdin); print(u[0]["id"] if u else "")' 2>/dev/null || true; }
    uid="$(_kc_user_id)"
    if [ -z "$uid" ]; then
        curl -sk -X POST "${base_url}/${keycloak_realm}/users" -H "$auth" -H "Content-Type: application/json" \
            -d "$(NAME="$name" EXTRA="$extra" python3 -c 'import os,json; print(json.dumps(dict(json.loads(os.environ["EXTRA"]), username=os.environ["NAME"], enabled=True)))')" >/dev/null
        uid="$(_kc_user_id)"
        [ -n "$uid" ] || { echo -e "${YELLOW}  → ユーザー ${name} を作成できませんでした${RESET}"; return 0; }
        echo -e "${GREEN}  → ユーザー ${name} を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → ユーザー ${name}: 作成済み${RESET}"
        [ "${KEYCLOAK_KEEP_PASSWORDS:-0}" != 1 ] || return 0
    fi
    [ -n "$password" ] || { echo -e "${YELLOW}  → ${name}: パスワード未設定です (Keycloak の Credentials で設定してください)${RESET}"; return 0; }
    code="$(PW="$password" python3 -c 'import os,json; print(json.dumps({"type": "password", "value": os.environ["PW"], "temporary": False}))' \
        | curl -sk -o /dev/null -w '%{http_code}' -X PUT "${base_url}/${keycloak_realm}/users/${uid}/reset-password" \
            -H "$auth" -H "Content-Type: application/json" --data-binary @-)"
    if [ "$code" = 204 ]; then echo -e "${GREEN}  → ${name}: 標準のパスワードを設定しました${RESET}"
    else echo -e "${YELLOW}  → ${name}: パスワードを設定できませんでした (HTTP ${code})${RESET}"; fi
}

# ─── Keycloak (keycloak namespace の既存共有インスタンス) に AI Agent 用の ───
# ─── レルム・クライアント・初期ユーザーを作成する ──────────────────────────
# KeycloakRealmImport CR は初回インポートしか反映されず、かつ他 namespace の
# Keycloak CR を跨いで参照できないため、Admin REST API を直接叩いて冪等に作成する。
# (これが無いと business-api が起動時に Keycloak realm "ai-agent" を見つけられず
# OidcCommonUtils で "OIDC Server is not available" → クラッシュループする。
# 2026-07-22, sandbox39 で発生・原因調査済み。deploy.sh の同名関数を移植した。)
provision_keycloak() {
    local keycloak_namespace="${KEYCLOAK_NAMESPACE:-keycloak}"
    local keycloak_realm="${KEYCLOAK_REALM:-ai-agent}"

    local keycloak_route_host
    keycloak_route_host="$(oc get route keycloak -n "$keycloak_namespace" -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    if [ -z "$keycloak_route_host" ]; then
        keycloak_route_host="$(oc get route -n "$keycloak_namespace" -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)"
    fi
    if [ -z "$keycloak_route_host" ]; then
        echo -e "${YELLOW}  警告: ${keycloak_namespace} namespace に Keycloak の Route が見つかりません。レルム作成をスキップします${RESET}"
        return 0
    fi

    if ! _wait_keycloak "$keycloak_route_host"; then
        echo -e "${RED}Keycloak が応答しません (https://${keycloak_route_host})。起動を確認してから再実行してください${RESET}" >&2
        return 1
    fi

    local admin_user admin_password base_url
    admin_user="${KEYCLOAK_ADMIN_USER:-$(oc get secret keycloak-initial-admin -n "$keycloak_namespace" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)}"
    admin_password="${KEYCLOAK_ADMIN_PASSWORD:-$(oc get secret keycloak-initial-admin -n "$keycloak_namespace" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d)}"
    if [ -z "$admin_user" ] || [ -z "$admin_password" ]; then
        echo -e "${YELLOW}  警告: Keycloak管理者認証情報を取得できません。レルム作成をスキップします${RESET}"
        return 0
    fi
    base_url="https://${keycloak_route_host}/admin/realms"

    # NOTE: master レルムの admin-cli トークンは既定で有効期限が60秒しかなく、
    # このステップ全体(存在確認GET x4 + 作成POST)を1つのトークンで
    # 使い回すと、途中でトークンが失効して "401 Unauthorized" になり
    # レルム作成以降が全て失敗することを実際に確認した(2026-07-24)。
    # そのため各ステップの直前で毎回トークンを取り直す。
    _kc_token() {
        curl -sk -X POST "https://${keycloak_route_host}/realms/master/protocol/openid-connect/token" \
            -d "grant_type=password" -d "client_id=admin-cli" \
            -d "username=${admin_user}" -d "password=${admin_password}" \
            | python3 -c 'import sys,json; print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null
    }

    local admin_token auth_header
    admin_token="$(_kc_token)"
    if [ -z "$admin_token" ]; then
        echo -e "${YELLOW}  警告: Keycloak管理者トークンの取得に失敗しました。レルム作成をスキップします${RESET}"
        return 0
    fi
    auth_header="Authorization: Bearer ${admin_token}"

    if [ "$(curl -sk -o /dev/null -w '%{http_code}' -H "$auth_header" "${base_url}/${keycloak_realm}")" != "200" ]; then
        auth_header="Authorization: Bearer $(_kc_token)"
        curl -sk -X POST "${base_url}" -H "$auth_header" -H "Content-Type: application/json" \
            -d "{\"id\":\"${keycloak_realm}\",\"realm\":\"${keycloak_realm}\",\"enabled\":true}" >/dev/null
        echo -e "${GREEN}  → レルム ${keycloak_realm} を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → レルム ${keycloak_realm}: 作成済み${RESET}"
    fi

    # ログイン画面の見出し (レルムの表示名)。Console のログインに使うので、Console の名前にする (べき等。他の設定は変えない)
    auth_header="Authorization: Bearer $(_kc_token)"
    curl -sk -X PUT "${base_url}/${keycloak_realm}" -H "$auth_header" -H "Content-Type: application/json" \
        -d '{"displayName":"Datamesh Console","displayNameHtml":"Datamesh Console"}' >/dev/null
    echo -e "${GREEN}  → レルムの表示名: Datamesh Console${RESET}"

    # ユーザープロファイル: メールアドレス・名・姓を必須にしない (必須だと、初回ログインで「Update Account Information」が出る)。
    # 既存の定義を取り、email / firstName / lastName の required だけを外して戻す (べき等。ほかの設定は変えない)
    auth_header="Authorization: Bearer $(_kc_token)"
    local up_json
    up_json="$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/users/profile" | python3 -c '
import sys, json
try:
    p = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ch = False
for a in p.get("attributes", []):
    if a.get("name") in ("email", "firstName", "lastName") and "required" in a:
        del a["required"]; ch = True
if ch: print(json.dumps(p))
' 2>/dev/null || true)"
    if [ -n "$up_json" ]; then
        curl -sk -X PUT "${base_url}/${keycloak_realm}/users/profile" -H "$auth_header" -H "Content-Type: application/json" -d "$up_json" >/dev/null
        echo -e "${GREEN}  → ユーザープロファイル: メール・名・姓を必須にしませんでした${RESET}"
    else
        echo -e "${YELLOW}  → ユーザープロファイル: メール・名・姓は必須ではありません${RESET}"
    fi

    # business-api用 confidentialクライアント (サービスアカウント有効)
    auth_header="Authorization: Bearer $(_kc_token)"
    if [ "$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/clients?clientId=business-api" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))' 2>/dev/null)" == "0" ]; then
        auth_header="Authorization: Bearer $(_kc_token)"
        curl -sk -X POST "${base_url}/${keycloak_realm}/clients" -H "$auth_header" -H "Content-Type: application/json" -d "{
      \"clientId\": \"business-api\",
      \"secret\": \"${KEYCLOAK_CLIENT_SECRET:-dev-client-secret}\",
      \"enabled\": true,
      \"standardFlowEnabled\": true,
      \"serviceAccountsEnabled\": true,
      \"directAccessGrantsEnabled\": true,
      \"redirectUris\": [\"*\"]
    }" >/dev/null
        echo -e "${GREEN}  → クライアント business-api を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → クライアント business-api: 作成済み${RESET}"
    fi

    # 画面(Datamesh Console)のログイン用 publicクライアント (Authorization Code + PKCE)。クライアント ID は datamesh-console (旧 chat-ui も残す。古い画面・トークンが使えなくなるため)
    for cid in datamesh-console chat-ui; do
    auth_header="Authorization: Bearer $(_kc_token)"
    if [ "$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/clients?clientId=${cid}" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))' 2>/dev/null)" == "0" ]; then
        auth_header="Authorization: Bearer $(_kc_token)"
        curl -sk -X POST "${base_url}/${keycloak_realm}/clients" -H "$auth_header" -H "Content-Type: application/json" -d "{
      \"clientId\": \"${cid}\",
      \"publicClient\": true,
      \"enabled\": true,
      \"standardFlowEnabled\": true,
      \"directAccessGrantsEnabled\": false,
      \"redirectUris\": [\"*\"],
      \"webOrigins\": [\"*\"],
      \"attributes\": {\"pkce.code.challenge.method\": \"S256\"}
    }" >/dev/null
        echo -e "${GREEN}  → クライアント ${cid} を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → クライアント ${cid}: 作成済み${RESET}"
    fi
    done

    # 標準のユーザー。プロビジョニングのたびに同じパスワードにそろえる (分からなくならないように)。手順は docs/keycloak-users.md
    # 既定はデモ用の分かりやすい値。変えるときは KEYCLOAK_INITIAL_USER_PASSWORD / KEYCLOAK_USER_PASSWORD (droneshop.sh init で保存)。
    # 利用者が自分で変えたパスワードを残すときは KEYCLOAK_KEEP_PASSWORDS=1
    local initial_username="${KEYCLOAK_INITIAL_USERNAME:-nmushino}"
    _kc_ensure_user "$initial_username" "${KEYCLOAK_INITIAL_USER_PASSWORD:-password0}" \
        "{\"firstName\": \"Noriaki\", \"lastName\": \"Mushino\", \"email\": \"${KEYCLOAK_INITIAL_USER_EMAIL:-nmushino@redhat.com}\"}"

    # 通常ユーザー (KEYCLOAK_NORMAL_USERS。空白区切り。既定: user1 user2 user3)。admin は付けない = Console では、
    # データプロダクト・データメッシュ・利用申請だけ使える利用者になる。
    # 既定のパスワードは user<N> が password<N>。それ以外の名前は、KEYCLOAK_USER_PASSWORD が無ければパスワード無しで作る。
    local nu pw
    for nu in ${KEYCLOAK_NORMAL_USERS:-user1 user2 user3}; do
        pw="${KEYCLOAK_USER_PASSWORD:-}"
        if [ -z "$pw" ] && [[ "$nu" =~ ^user([0-9]+)$ ]]; then pw="password${BASH_REMATCH[1]}"; fi
        _kc_ensure_user "$nu" "$pw" "{}"
    done

    # 承認・設定変更など「状態を変える API」を許可するレルムロール admin (orchestrator の APPROVER_ROLES と
    # Datamesh Console の承認が検証する)。ロールを作り、承認者に付与する (冪等)。
    # 承認者は KEYCLOAK_APPROVER_USERS (空白区切り。既定: 初期ユーザー) で指定する。
    auth_header="Authorization: Bearer $(_kc_token)"
    if [ "$(curl -sk -o /dev/null -w '%{http_code}' -H "$auth_header" "${base_url}/${keycloak_realm}/roles/admin")" != "200" ]; then
        curl -sk -X POST "${base_url}/${keycloak_realm}/roles" -H "$auth_header" -H "Content-Type: application/json" \
            -d '{"name":"admin","description":"承認・設定変更などの管理操作 (Datamesh Console / orchestrator)"}' >/dev/null
        echo -e "${GREEN}  → レルムロール admin を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → レルムロール admin: 作成済み${RESET}"
    fi
    local approver role_json uid
    role_json="$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/roles/admin")"
    for approver in ${KEYCLOAK_APPROVER_USERS:-${initial_username}}; do
        uid="$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/users?username=${approver}&exact=true" | python3 -c 'import sys,json; u=json.load(sys.stdin); print(u[0]["id"] if u else "")' 2>/dev/null || true)"
        [ -n "$uid" ] || { echo -e "${YELLOW}  → ${approver}: ユーザーが見つからないため admin の付与をスキップ${RESET}"; continue; }
        if curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/users/${uid}/role-mappings/realm" | grep -q '"name":"admin"'; then
            echo -e "${YELLOW}  → ${approver}: admin 付与済み${RESET}"
        else
            curl -sk -X POST "${base_url}/${keycloak_realm}/users/${uid}/role-mappings/realm" -H "$auth_header" -H "Content-Type: application/json" -d "[${role_json}]" >/dev/null
            echo -e "${GREEN}  → ${approver} にロール admin を付与しました${RESET}"
        fi
    done

    # Developer Hub のスキャフォルダ (トピック作成依頼) が Orchestrator を呼ぶための confidential クライアント
    # (client credentials のみ)。サービスアカウントに admin を付け、/api/v1/approve (承認) も呼べるようにする。
    auth_header="Authorization: Bearer $(_kc_token)"
    if [ "$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/clients?clientId=rhdh-scaffolder" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))' 2>/dev/null)" == "0" ]; then
        curl -sk -X POST "${base_url}/${keycloak_realm}/clients" -H "$auth_header" -H "Content-Type: application/json" -d '{
      "clientId": "rhdh-scaffolder", "publicClient": false, "enabled": true, "serviceAccountsEnabled": true,
      "standardFlowEnabled": false, "directAccessGrantsEnabled": false, "clientAuthenticatorType": "client-secret"
    }' >/dev/null
        echo -e "${GREEN}  → クライアント rhdh-scaffolder を作成しました${RESET}"
    else
        echo -e "${YELLOW}  → クライアント rhdh-scaffolder: 作成済み${RESET}"
    fi
    local rcid sa_uid
    rcid="$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/clients?clientId=rhdh-scaffolder" | python3 -c 'import sys,json; c=json.load(sys.stdin); print(c[0]["id"] if c else "")' 2>/dev/null || true)"
    sa_uid="$(curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/clients/${rcid}/service-account-user" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("id",""))' 2>/dev/null || true)"
    if [ -n "$sa_uid" ] && ! curl -sk -H "$auth_header" "${base_url}/${keycloak_realm}/users/${sa_uid}/role-mappings/realm" | grep -q '"name":"admin"'; then
        curl -sk -X POST "${base_url}/${keycloak_realm}/users/${sa_uid}/role-mappings/realm" -H "$auth_header" -H "Content-Type: application/json" -d "[${role_json}]" >/dev/null
        echo -e "${GREEN}  → rhdh-scaffolder のサービスアカウントにロール admin を付与しました${RESET}"
    fi
    # シークレットは、Developer Hub の Secret に入れた値と同じにする (lib/scaffolder-secret.sh)。作成済みでも合わせる。
    # 値は、引数や画面に出さないよう、標準入力で渡す。
    local scaffolder code
    scaffolder="$(scaffolder_secret)" || return 1
    code="$(printf '{"clientId":"rhdh-scaffolder","secret":"%s"}' "$scaffolder" \
        | curl -sk -o /dev/null -w '%{http_code}' -X PUT "${base_url}/${keycloak_realm}/clients/${rcid}" \
            -H "Authorization: Bearer $(_kc_token)" -H "Content-Type: application/json" --data-binary @-)"
    if [ "$code" = 204 ]; then echo -e "${GREEN}  → rhdh-scaffolder のシークレットを、Developer Hub と同じ値にしました${RESET}"
    else echo -e "${YELLOW}  警告: rhdh-scaffolder のシークレットを設定できません (HTTP ${code})。トピック作成依頼は失敗します${RESET}"; fi

    # business-api の OIDC 設定は internal Route hostname (sso.apps...) 経由の
    # 外部到達性が pod ネットワークから無い場合があるため、discovery で返る
    # jwks_uri 等の外部URLに頼らず、内部 Service (https://keycloak.<ns>.svc.cluster.local:8443)
    # を discovery 無効化 + 相対パス指定で使う構成を前提とする
    # (business-api-config ConfigMap の keycloak-url、および
    # QUARKUS_OIDC_DISCOVERY_ENABLED=false 等の env は deploy() 側で設定する)。
}

# ─── mm2-tokens: A/B/C サイトの Kafka 書き込み用トークンを設定 ─────────────────
# KafkaTopic/KafkaMirrorMaker2 CR の get/list/create/update/patch のみを許可する
# 最小権限 ServiceAccount (ai-agent-mm2-operator) のトークンを、
# ai-agent-platform namespace の <site>-mm2-pause-token Secret に反映する。
# これが無いと tools/kafka/admin_tools.py の create_kafka_topic (managed=True) /
# delete_kafka_topic が「K8s API 認証情報が未設定」で失敗する。
#
# サイトAPIサーバーのURLを入力すると、その cluster を指す `oc login` 済みの
# context (quarkusdroneshop-demo/<cluster>/admin または default/<cluster>/admin
# 等、`oc login`が生成する命名規則) が既にキャッシュされていないか自動検出する。
# 見つかればサイト管理者パスワードを再入力させずにその場でSA/Role/トークンを
# 発行する。見つからない場合のみ、事前に発行済みのトークンを対話入力させる
# (フォールバック)。各サイトは空Enterでスキップ可能。
_mm2_site_namespace="${DEMO_NS:-quarkusdroneshop-demo}"
_mm2_sa="ai-agent-mm2-operator"

# API サーバー URL からキャッシュ済み context 名を推測して1つ返す
# (`oc login <server>` が既定で生成する `<namespace>/<cluster>/<user>` 形式の
# 命名規則に依拠。見つからなければ何も出力せず失敗する)。
_mm2_guess_context() {
    local server="$1"
    local cluster
    cluster="$(echo "$server" | sed -E 's#^https?://##' | sed 's/\./-/g')"
    local guess
    for guess in \
        "${_mm2_site_namespace}/${cluster}/admin" \
        "default/${cluster}/admin"; do
        if oc config get-contexts "$guess" &>/dev/null; then
            if timeout 8 oc --context="$guess" whoami &>/dev/null; then
                echo "$guess"
                return 0
            fi
        fi
    done
    return 1
}

# 指定 context 上の $_mm2_site_namespace に SA/Role/RoleBinding/長期トークン
# Secret を作成し、トークン文字列を標準出力する。
_mm2_provision_sa_token() {
    local ctx="$1"

    oc --context="$ctx" create serviceaccount "$_mm2_sa" -n "$_mm2_site_namespace" \
        --dry-run=client -o yaml | oc --context="$ctx" apply -f - >/dev/null

    cat <<EOF | oc --context="$ctx" apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${_mm2_sa}
  namespace: ${_mm2_site_namespace}
rules:
  - apiGroups: ["kafka.strimzi.io"]
    resources: ["kafkatopics", "kafkamirrormaker2s"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
EOF

    cat <<EOF | oc --context="$ctx" apply -f - >/dev/null
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${_mm2_sa}
  namespace: ${_mm2_site_namespace}
subjects:
  - kind: ServiceAccount
    name: ${_mm2_sa}
    namespace: ${_mm2_site_namespace}
roleRef:
  kind: Role
  name: ${_mm2_sa}
  apiGroup: rbac.authorization.k8s.io
EOF

    cat <<EOF | oc --context="$ctx" apply -f - >/dev/null
apiVersion: v1
kind: Secret
metadata:
  name: ${_mm2_sa}-longlived-token
  namespace: ${_mm2_site_namespace}
  annotations:
    kubernetes.io/service-account.name: ${_mm2_sa}
type: kubernetes.io/service-account-token
EOF

    sleep 3
    oc --context="$ctx" get secret "${_mm2_sa}-longlived-token" -n "$_mm2_site_namespace" \
        -o jsonpath='{.data.token}' | base64 -d
}

# キャッシュ済み context が見つからなかった場合のフォールバック。
# ユーザー名/パスワードでその場で oc login し、SA/トークンを自動発行して
# 標準出力に返す。処理後は必ず元の context に戻す(現在の接続クラスターを
# 変えたままにしない)。
_mm2_login_and_provision() {
    local server="$1" user="$2" pass="$3"
    local orig_ctx new_ctx token
    orig_ctx="$(oc config current-context 2>/dev/null || true)"

    if ! oc login "$server" -u "$user" -p "$pass" --insecure-skip-tls-verify=true >/dev/null 2>&1; then
        echo -e "${RED}  ログインに失敗しました (${server})${RESET}" >&2
        [ -n "$orig_ctx" ] && oc config use-context "$orig_ctx" >/dev/null 2>&1
        return 1
    fi

    new_ctx="$(oc config current-context)"
    oc project "$_mm2_site_namespace" >/dev/null 2>&1 || true
    token="$(_mm2_provision_sa_token "$new_ctx")"

    [ -n "$orig_ctx" ] && oc config use-context "$orig_ctx" >/dev/null 2>&1

    [ -n "$token" ] && echo "$token"
}

# 既定: サイトの kubeconfig (.droneshop/kubeconfig-<A|B|C>、または SITE_KUBECONFIG_<X>) があるサイトは、
# secrets.sh に任せる (パスワード入力なし。足りないときだけ作る。作り直しは droneshop.sh secrets apply --rotate)。
# kubeconfig が無い、またはログインが切れているサイトだけ、従来どおり対話入力にする。
mm2_tokens() {
    if [ "${TOPOLOGY:-multi}" = single ]; then
        echo "1 クラスタ構成は MirrorMaker2 を使わないため、MM2 のトークンは設定しません"
        return 0
    fi
    local state="${DRONESHOP_STATE_DIR:-$SCRIPT_DIR/../.droneshop}" letter var kc names="" manual=0 lower
    _mm2_skip=""
    for letter in A B C; do
        var="SITE_KUBECONFIG_$letter"; kc="${!var:-$state/kubeconfig-$letter}"
        lower="$(echo "$letter" | tr 'A-C' 'a-c')site"
        if [ -f "$kc" ] && KUBECONFIG="$kc" oc whoami >/dev/null 2>&1; then
            names="${names:+$names,}${lower}-mm2-pause-token"; _mm2_skip="$_mm2_skip $lower"
        else
            manual=1
        fi
    done
    if [ -n "$names" ]; then
        # DH (この Secret を置くクラスター) は、現在の接続先を使う。SITE_KUBECONFIG_DH があればそれを優先
        local dh="${SITE_KUBECONFIG_DH:-$state/kubeconfig-DH}"
        [ -f "$dh" ] || dh="${KUBECONFIG:-$HOME/.kube/config}"
        echo -e "${BLUE}kubeconfig のあるサイトは、パスワード入力なしで反映します: ${names}${RESET}"
        SITE_KUBECONFIG_DH="$dh" "$SCRIPT_DIR/secrets.sh" apply --only "$names" || return 1
    fi
    if [ "$manual" = 1 ]; then
        echo -e "${YELLOW}kubeconfig が無い (またはログイン切れの) サイトがあります。そのサイトだけ、従来の対話入力で設定します${RESET}"
        _mm2_tokens_interactive
    fi
}

_mm2_tokens_interactive() {
    if [ "${ASSUME_YES:-}" = "1" ]; then
        echo -e "${YELLOW}非対話実行のため、kubeconfig が無いサイトの MM2 トークンは、設定しません。clusters.env に A/B/C を設定して、./droneshop.sh secrets apply を実行してください${RESET}"
        return 0
    fi
    _sync_repo

    echo -e "${BLUE}A/B/Cサイトの Kafka書き込み用トークンを設定します(不要なサイトは空Enterでスキップ)${RESET}"

    local site prefix server_var token_var server token ctx
    for site in asite bsite csite; do
        case " ${_mm2_skip:-} " in *" $site "*) continue ;; esac   # kubeconfig で反映済みのサイトは、聞かない
        prefix="$(echo "$site" | tr '[:lower:]' '[:upper:]')"
        server_var="${prefix}_MM2_API_SERVER"
        token_var="${prefix}_MM2_TOKEN"

        read -rp "[${site}] API サーバー URL (例: https://api.xxx.opentlc.com:6443) : " server
        if [ -z "$server" ]; then
            echo -e "${YELLOW}[${site}] スキップします${RESET}"
            continue
        fi

        token=""
        ctx="$(_mm2_guess_context "$server" || true)"
        if [ -n "$ctx" ]; then
            echo -e "${GREEN}[${site}] ログイン済みcontext (${ctx}) を検出。SA/トークンを自動発行します${RESET}"
            token="$(_mm2_provision_sa_token "$ctx")"
            if [ -z "$token" ]; then
                echo -e "${YELLOW}[${site}] 自動発行に失敗しました。トークンを手入力してください${RESET}" >&2
            fi
        fi

        if [ -z "$token" ]; then
            local site_user site_pass
            read -rp "[${site}] ユーザー名: " site_user
            read -rsp "[${site}] パスワード: " site_pass
            echo ""
            if [ -n "$site_user" ] && [ -n "$site_pass" ]; then
                echo -e "${BLUE}[${site}] ${server} にログインしてSA/トークンを発行中...${RESET}"
                token="$(_mm2_login_and_provision "$server" "$site_user" "$site_pass" || true)"
            fi
        fi
        if [ -z "$token" ]; then
            echo -e "${RED}[${site}] トークンを取得できなかったためスキップします${RESET}" >&2
            continue
        fi
        echo -e "${GREEN}[${site}] トークン取得完了${RESET}"

        export "${server_var}=${server}"
        export "${token_var}=${token}"
    done

    if [ -z "${ASITE_MM2_API_SERVER:-}${BSITE_MM2_API_SERVER:-}${CSITE_MM2_API_SERVER:-}" ]; then
        echo -e "${YELLOW}全サイトがスキップされました。何も実行せず終了します。${RESET}"
        return 0
    fi

    echo -e "${BLUE}provision-site-mm2-tokens.sh を実行中...${RESET}"
    NAMESPACE="$AI_AGENT_NAMESPACE" "${PLATFORM_DIR}/scripts/provision-site-mm2-tokens.sh"

    echo -e "${GREEN}mm2-tokens 完了${RESET}"
}

# KubeletConfig を当てると、ノードが再起動する (1 ノードなら API も止まる)。全 master の Pod 上限が変わり、
# MachineConfigPool の更新が終わるまで待つ。当て済みなら、すぐに戻る。
# Pod 上限の引き上げ (KubeletConfig) は、control-plane を順に再起動するので、十数分かかる。
# worker ノードがあり、Pod の空きが足りるクラスタでは要らない。RAISE_MAX_PODS=1 で必ず引き上げ、0 で引き上げない。
# 適用済み (KubeletConfig がある)、worker が無い、状態を読めない場合は、これまでどおり引き上げる
_need_max_pods() {
    case "${RAISE_MAX_PODS:-}" in 1) return 0 ;; 0) return 1 ;; esac
    ! oc get kubeletconfig increase-max-pods >/dev/null 2>&1 || return 0
    local nodes pods free need="${MIN_FREE_PODS:-150}"
    nodes="$(oc get nodes -l 'node-role.kubernetes.io/worker,!node-role.kubernetes.io/master' \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.allocatable.pods}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null)" || return 0
    [ -n "$nodes" ] || return 0
    pods="$(oc get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed \
        -o custom-columns=NODE:.spec.nodeName --no-headers 2>/dev/null)" || return 0
    [ -n "$pods" ] || return 0
    free="$(awk 'NR==FNR { if ($3 == "True") cap[$1] = $2; next } ($1 in cap) { cap[$1]-- } END { s = 0; for (n in cap) s += cap[n]; print s }' \
        <(printf '%s\n' "$nodes") <(printf '%s\n' "$pods"))"
    [ "${free:-0}" -lt "$need" ] || { echo "  worker ノードの Pod の空きは ${free} 個 (${need} 個以上) です"; return 1; }
}

_wait_max_pods() {
    local want=500 end pods updated
    end=$(( SECONDS + ${MCP_WAIT_SECONDS:-1800} ))
    while :; do
        pods="$(oc get nodes -l node-role.kubernetes.io/master -o jsonpath='{.items[*].status.allocatable.pods}' 2>/dev/null || true)"
        updated="$(oc get mcp master -o jsonpath='{.status.conditions[?(@.type=="Updated")].status}' 2>/dev/null || true)"
        if [ "$updated" = True ] && [ -n "$pods" ] && ! tr ' ' '\n' <<<"$pods" | grep -qvx "$want"; then
            echo -e "${GREEN}  → Pod 上限 ${want} が反映されました${RESET}"; return 0
        fi
        if [ "$SECONDS" -ge "$end" ]; then
            echo -e "${RED}ノードの更新が終わりません。'oc get mcp master' を確認し、終わってから再実行してください${RESET}" >&2
            return 1
        fi
        echo "  ノードの更新 (再起動) を待っています…"
        sleep "${MCP_WAIT_INTERVAL:-30}"
    done
}

# 再起動の直後は、Keycloak がまだ応答しない。最大 10 分待つ
_wait_keycloak() { # host
    local i=0
    until [ "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' "https://$1/realms/master" || true)" = 200 ]; do
        i=$((i+1))
        [ "$i" -lt "${KEYCLOAK_WAIT_TRIES:-60}" ] || return 1
        sleep "${KEYCLOAK_WAIT_INTERVAL:-10}"
    done
}

# ノードの再起動の直後は、controller-manager が動き出すまで builder と pull 用の Secret ができない。
# その前に Pod を作ると pull に失敗し、ビルドは "serviceaccounts builder not found" で止まる。
_wait_builder_sa() {
    local i=0
    until [ -n "$(oc get sa builder -n "${AI_AGENT_NAMESPACE}" -o jsonpath='{.imagePullSecrets[*].name}' 2>/dev/null)" ]; do
        i=$((i+1))
        if [ "$i" -gt "${BUILDER_WAIT_TRIES:-60}" ]; then
            echo -e "${RED}builder サービスアカウントが準備できません。'oc get pods -n openshift-controller-manager' を確認してください${RESET}" >&2
            return 1
        fi
        [ "$i" = 1 ] && echo "  builder サービスアカウントの準備を待っています…"
        sleep "${BUILDER_WAIT_INTERVAL:-10}"
    done
}

# ─── setup: 前提 Operator のインストール ───────────────────────────────────────
setup() {
    # Streams for Apache Kafka (旧 AMQ Streams) は quarkusdroneshop 側 (ocpdeploy.sh) の
    # リモートクラスターに既に導入済みだが、このクラスター自体には未導入のため、
    # openshift-operators (AllNamespaces) に共通コンポーネントとして新規インストールする。

    echo -e "${BLUE}=== [1/9] ノードあたりの Pod 上限引き上げ ===${RESET}"
    # デフォルト 250 だと RHACM 等の追加コンポーネントがスケジュールできなくなるため、
    # master プールに適用する（このクラスターは全ノードが master ロールを兼ねる構成の
    # ため、worker プールを対象にしても実ノードに反映されない）。
    # MachineConfig の再展開が走り、対象ノードが再起動する点に注意。
    # 既に適用済みなら oc apply は無変更で完了する。
    if _need_max_pods; then
    cat <<'KUBELETCFG' | oc apply -f -
apiVersion: machineconfiguration.openshift.io/v1
kind: KubeletConfig
metadata:
  name: increase-max-pods
spec:
  machineConfigPoolSelector:
    matchLabels:
      pools.operator.machineconfiguration.openshift.io/master: ""
  kubeletConfig:
    maxPods: 500
    podsPerCore: 0
KUBELETCFG
    _wait_max_pods || return 1
    else
        echo -e "${GREEN}  → Pod 上限は変えません (ノードの再起動はしません)${RESET}"
    fi

    echo -e "${BLUE}=== [2/9] Skupper 接続確認 ===${RESET}"
    # NOTE: `oc get csv ... | grep -q ...` は pipefail 環境下で誤判定を起こす (SIGPIPE)。
    # 必ず一度変数に capture してから grep する。
    local ALL_CSV
    ALL_CSV="$(oc get csv --all-namespaces 2>/dev/null || true)"
    if grep -q "skupper-operator.*Succeeded" <<<"${ALL_CSV}"; then
        echo -e "${GREEN}  → Skupper Operator は既に共通導入済みです ✓${RESET}"
    else
        echo -e "${YELLOW}  ⚠ Skupper Operator が見つかりません。手動でインストールしてください${RESET}"
    fi

    # Tekton Pipelines / Keycloak は cluster-wide (AllNamespaces) Operator のため、
    # 既に別の Namespace (openshift-operators / keycloak 等) にインストール済みであれば
    # 共通コンポーネントとして扱い、ここでの再インストールはスキップする。
    echo -e "${BLUE}=== [3/9] 共通コンポーネントの確認 (Pipelines / Keycloak) ===${RESET}"
    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    _require_operator "OpenShift Pipelines (Tekton)" tektonconfigs.operator.tekton.dev || return 1
    echo -e "${GREEN}  → OpenShift Pipelines (Tekton) Operator を確認しました ✓${RESET}"
    if grep -qi "rhbk-operator.*Succeeded" <<<"${ALL_CSV}"; then
        echo -e "${YELLOW}  → Keycloak (RHBK) Operator は既に共通導入済みです。スキップします${RESET}"
    else
        echo -e "${YELLOW}  ⚠ Keycloak (RHBK) Operator が見つかりません。手動でインストールしてください${RESET}"
    fi

    echo -e "${BLUE}=== [4/9] Streams for Apache Kafka Operator のインストール ===${RESET}"

    # このクラスター自体には Streams for Apache Kafka (Strimzi) が未導入のため、
    # openshift-operators (AllNamespaces) に共通コンポーネントとして新規インストールする。
    # (パッケージ名は amq-streams のままだが、表示名は Streams for Apache Kafka)
    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    _require_operator "Streams for Apache Kafka" kafkas.kafka.strimzi.io kafkanodepools.kafka.strimzi.io kafkatopics.kafka.strimzi.io || return 1
    if oc get kafka aiagent-cluster -n openshift-operators >/dev/null 2>&1; then
        echo -e "${YELLOW}  → Kafka クラスター aiagent-cluster は既にあります。スキップします${RESET}"
    else
        oc apply -f - <<EOF
---
apiVersion: kafka.strimzi.io/v1beta2
kind: Kafka
metadata:
  annotations:
    strimzi.io/kraft: enabled
    strimzi.io/node-pools: enabled
  name: aiagent-cluster
  namespace: openshift-operators
  labels:
    environment: dev
spec:
  kafka:
    version: "4.1.0"
    controllerReplicas: 3
    config:
      process.roles: "controller,broker"
      controller.listener.names: CONTROLLER
      log.dirs: "/var/lib/kafka/data"
      offsets.topic.replication.factor: 3
      transaction.state.log.replication.factor: 3
      transaction.state.log.min.isr: 2
      default.replication.factor: 3
      min.insync.replicas: 2
    listeners:
      - name: plain
        port: 9092
        type: internal
        tls: false
      - name: tls
        port: 9093
        type: internal
        tls: true
  entityOperator:
    topicOperator: {}
    userOperator: {}
---
apiVersion: kafka.strimzi.io/v1beta2
kind: KafkaNodePool
metadata:
  name: agent-cluster-controllers
  namespace: openshift-operators
  labels:
    strimzi.io/cluster: aiagent-cluster
spec:
  replicas: 3
  roles:
    - controller
  storage:
    type: persistent-claim
    size: 10Gi
    deleteClaim: false
---
apiVersion: kafka.strimzi.io/v1beta2
kind: KafkaNodePool
metadata:
  name: agent-cluster-brokers
  namespace: openshift-operators
  labels:
    strimzi.io/cluster: aiagent-cluster
spec:
  replicas: 3
  roles:
    - broker
  storage:
    type: persistent-claim
    size: 10Gi
    deleteClaim: false
---
apiVersion: kafka.strimzi.io/v1beta2
kind: KafkaTopic
metadata:
  name: history
  namespace: openshift-operators
  labels:
    strimzi.io/cluster: aiagent-cluster
spec:
  partitions: 10
  replicas: 3
  config:
    retention.ms: 604800000
    segment.bytes: 1073741824
EOF

        echo -e "${GREEN}  → Kafka クラスター aiagent-cluster を openshift-operators に作成しました${RESET}"
    fi

    echo -e "${BLUE}=== [5/9] Streams for Apache Kafka Console のインストール ===${RESET}"

    # パッケージ名は amq-streams-console のままだが、表示名は Streams for Apache Kafka Console
    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    _require_subscription "Streams for Apache Kafka Console" amq-streams-console openshift-operators || return 1
    _wait_operator "openshift-operators" "amq-streams-console" 300

    echo -e "${BLUE}=== [6/9] OpenShift AI Operator (RHOAI) のインストール ===${RESET}"

    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    _require_operator "OpenShift AI (RHOAI)" datascienceclusters.datasciencecluster.opendatahub.io || return 1
    echo -e "${GREEN}  → RHOAI Operator を確認しました ✓${RESET}"

    # DataScienceCluster の作成 (RHOAI 3.x)
    echo -e "${BLUE}=== [7/9] DataScienceCluster の作成 ===${RESET}"
    if oc get datasciencecluster default-dsc &>/dev/null; then
        echo -e "${YELLOW}  → DataScienceCluster は既に存在します${RESET}"
    else
        oc apply -f - <<EOF
apiVersion: datasciencecluster.opendatahub.io/v3
kind: DataScienceCluster
metadata:
  name: default-dsc
spec:
  # 書かないコンポーネントは Removed。KServe の前提の Service Mesh 3 は operators ステージで入れる
  components:
    kserve:
      managementState: Managed
    workbenches:
      managementState: Managed
EOF
        echo -e "${GREEN}  → DataScienceCluster を作成しました${RESET}"
    fi

    echo -e "${BLUE}=== [8/9] AI Agent Platform Namespace の作成 ===${RESET}"
    oc new-project "${AI_AGENT_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  Namespace ${AI_AGENT_NAMESPACE} は既に存在します${RESET}"

    # anyuid SCC — AI Agent は UID 1001、Business API は UID 185 で動作
    oc adm policy add-scc-to-user anyuid \
        -z default -n "${AI_AGENT_NAMESPACE}" 2>/dev/null || true

    # postgresql (bitnami/postgresql系イメージ) は起動時に fsGroup=26 を要求するが、
    # restricted-v2/v3 SCC はこれを許可せず "unable to validate against any
    # security context constraint" で Pod が永久に FailedCreate になっていた
    # (2026-07-22, sandbox39 で発生・原因調査済み)。default SA には既に anyuid を
    # 付与済みだが、念のため postgresql の Deployment が使う default SA にも
    # 明示的に再付与しておく (上の行と同じ SA だが、実行順序の意図を明確化するため)。
    oc adm policy add-scc-to-user anyuid \
        -z default -n "${AI_AGENT_NAMESPACE}" 2>/dev/null || true

    echo -e "${BLUE}=== [9/9] Keycloak レルム・クライアント・初期ユーザーの作成 ===${RESET}"
    provision_keycloak

    echo ""
    echo -e "${GREEN}========================================${RESET}"
    echo -e "${GREEN}セットアップ完了${RESET}"
    echo -e "${GREEN}========================================${RESET}"
    echo -e "${YELLOW}次のステップ:${RESET}"
    echo -e "  1. ${CYAN}./script/aiagent.sh vllm${RESET}    — vLLM モデルサービングをデプロイ"
    echo -e "  2. ${CYAN}./script/aiagent.sh deploy${RESET}  — AI Agent Platform をデプロイ"
}

# ─── gemma: 普段使いの小型モデル (Gemma 4 E2B) を CPU の llama.cpp で常設する ─────
# 起動時に Hugging Face からモデルを取得するので、Ready まで時間がかかる
gemma() {
    _require oc
    oc create namespace "${MODEL_NAMESPACE}" --dry-run=client -o yaml | oc apply -f - || return 1
    oc apply -f "${SCRIPT_DIR}/../openshift/llama-gemma4-e2b.yaml" || return 1
    oc rollout status deployment/llama-gemma4-e2b -n "${MODEL_NAMESPACE}" --timeout=900s
}

# ─── vllm: オープンモデル (Qwen3-32B-FP8) を GPU ノード上の素の vLLM で提供 ────────
# KServe/RHOAI は使わない (Service Mesh/Serverless Operator が不要)。
# 1) gpu-setup.sh で GPU Operator + GPU ノードを確保 (容量不足なら タイプ x AZ を順に試す)
# 2) GPU ノードの AZ に EBS PVC を固定して モデルをダウンロード → vLLM 起動
vllm() {
    _require oc
    echo -e "${BLUE}=== vLLM (Qwen3-32B-FP8) のデプロイ ===${RESET}"
    local manifest="${SCRIPT_DIR}/../openshift/vllm-qwen3-32b.yaml"
    [ -f "${manifest}" ] || { echo -e "${RED}マニフェストが見つかりません: ${manifest}${RESET}" >&2; return 1; }

    if [ "${SKIP_GPU_NODE:-0}" != 1 ]; then
        echo -e "${BLUE}[1/3] GPU Operator / GPU ノードの確保${RESET}"
        "${SCRIPT_DIR}/gpu-setup.sh" all || { echo -e "${RED}GPU を確保できませんでした${RESET}" >&2; return 1; }
    fi

    local zone
    zone="$(oc get nodes -l node-role.kubernetes.io/gpu -o jsonpath='{.items[0].metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null || true)"
    [ -n "${zone}" ] || zone="$(oc get nodes -o json | python3 -c 'import json,sys
for n in json.load(sys.stdin)["items"]:
    if int(n["status"].get("allocatable",{}).get("nvidia.com/gpu","0"))>0:
        print(n["metadata"]["labels"].get("topology.kubernetes.io/zone","")); break')"
    [ -n "${zone}" ] || { echo -e "${RED}GPU ノードの AZ を特定できません${RESET}" >&2; return 1; }
    echo -e "${BLUE}[2/3] マニフェスト適用 (AZ: ${zone})${RESET}"
    sed "s|ZONE_PLACEHOLDER|${zone}|g" "${manifest}" | oc apply -f -

    echo -e "${BLUE}[3/3] モデルのダウンロードと vLLM の起動を待機 (最大 60 分)${RESET}"
    local i=0 r=""
    while [ "$i" -lt 360 ]; do
        r="$(oc get deploy vllm-qwen3-32b -n "${MODEL_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
        [ "${r}" = "1" ] && break
        if [ $((i % 6)) -eq 0 ]; then echo -e "${YELLOW}  → 待機中... ($((i*10))s)${RESET}"; fi
        sleep 10; i=$((i+1))
    done
    if [ "${r}" = "1" ]; then
        echo -e "${GREEN}vLLM Ready: http://vllm-qwen3-32b.${MODEL_NAMESPACE}.svc.cluster.local:8000/v1 (model: qwen3-32b)${RESET}"
    else
        echo -e "${YELLOW}⚠ 時間内に Ready になりませんでした。oc get pods -n ${MODEL_NAMESPACE} を確認してください${RESET}"; return 1
    fi
}

# ─── build-agent: ローカルソースから各イメージを OpenShift 上でビルド (:dev タグ) ───
# Pipelines Operator が無い環境向け。dev overlay が参照する
# image-registry.../ai-agent-platform/<name>:dev を BuildConfig(binary) で作る。
# 対象は BUILD_COMPONENTS (既定: "orchestrator mcp-server business-api")
_bin_build() {
    local name="$1" dockerfile="$2" ctx="$3"
    oc get project "${AI_AGENT_NAMESPACE}" &>/dev/null || oc new-project "${AI_AGENT_NAMESPACE}" >/dev/null
    if ! oc get bc "${name}" -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
        oc new-build --name "${name}" --binary --strategy=docker --to="${name}:dev" -n "${AI_AGENT_NAMESPACE}" >/dev/null
    fi
    oc patch bc "${name}" -n "${AI_AGENT_NAMESPACE}" --type merge \
        -p "{\"spec\":{\"strategy\":{\"dockerStrategy\":{\"dockerfilePath\":\"${dockerfile}\"}}}}" >/dev/null
    _wait_builder_sa || return 1
    echo -e "${BLUE}--- ${name} をビルド ---${RESET}"
    oc start-build "${name}" --from-dir="${ctx}" --follow -n "${AI_AGENT_NAMESPACE}"
}

build_agent() {
    _require oc rsync
    local src="${LOCAL_PLATFORM_DIR:-$(cd "$(dirname "$0")" && pwd)/../../datamesh-ai-agent-platform}"
    [ -f "${src}/agent/orchestrator/Dockerfile" ] || { echo -e "${RED}ソースが見つかりません: ${src}${RESET}" >&2; return 1; }
    local comps="${BUILD_COMPONENTS:-orchestrator mcp-server business-api}" c ctx
    ctx="$(mktemp -d)"
    rsync -a --exclude .git --exclude node_modules --exclude frontend --exclude backend --exclude book --exclude docs --exclude tests "${src}/" "${ctx}/"
    for c in ${comps}; do
        case "$c" in
            orchestrator) _bin_build ai-agent-orchestrator agent/orchestrator/Dockerfile "${ctx}" ;;
            mcp-server)   _bin_build mcp-server mcp-server/Dockerfile "${ctx}" ;;
            business-api)
                (cd "${src}/backend/business-api" && ./mvnw -q package -DskipTests 2>/dev/null || mvn -q package -DskipTests) || { echo -e "${RED}business-api の Maven ビルドに失敗${RESET}" >&2; return 1; }
                _bin_build business-api src/main/docker/Dockerfile.jvm "${src}/backend/business-api" ;;
            *) echo -e "${YELLOW}不明なコンポーネント: $c${RESET}" ;;
        esac || { rm -rf "${ctx}"; return 1; }
    done
    rm -rf "${ctx}"
    local reg="image-registry.openshift-image-registry.svc:5000/${AI_AGENT_NAMESPACE}"
    for c in ai-agent-orchestrator mcp-server business-api; do
        oc get deployment "${c}" -n "${AI_AGENT_NAMESPACE}" &>/dev/null || continue
        oc set image "deployment/${c}" "*=${reg}/${c}:dev" -n "${AI_AGENT_NAMESPACE}" >/dev/null 2>&1 || true
        oc rollout restart "deployment/${c}" -n "${AI_AGENT_NAMESPACE}" >/dev/null 2>&1 || true
    done
    oc scale deployment/mcp-server -n "${AI_AGENT_NAMESPACE}" --replicas=1 >/dev/null 2>&1 || true
    echo -e "${GREEN}  → ビルド完了。Deployment を再起動しました${RESET}"
}

# ─── OpenMetadata の ingestion-bot JWT を取得 (標準の admin 資格情報でログイン) ───
# OM_ADMIN_EMAIL / OM_ADMIN_PASSWORD で上書き可。取得できなければ非 0 を返す。
_fetch_om_jwt() {
    local host base pw
    host="$(oc get route openmetadata -n openmetadata -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "${host}" ] || host="$(oc get route om-proxy -n openmetadata -o jsonpath='{.spec.host}' 2>/dev/null || true)"
    [ -n "${host}" ] || return 1
    base="https://${host}"
    pw="$(printf '%s' "${OM_ADMIN_PASSWORD:-admin}" | base64)"
    python3 - "${base}" "${OM_ADMIN_EMAIL:-admin@open-metadata.org}" "${pw}" <<'PY' 2>/dev/null
import json,ssl,sys,urllib.request
base,email,pw=sys.argv[1:4]
ctx=ssl.create_default_context(); ctx.check_hostname=False; ctx.verify_mode=ssl.CERT_NONE
def call(path,data=None,tok=None):
    h={"Content-Type":"application/json"}
    if tok: h["Authorization"]="Bearer "+tok
    r=urllib.request.Request(base+path,data=json.dumps(data).encode() if data else None,headers=h)
    return json.load(urllib.request.urlopen(r,timeout=30,context=ctx))
tok=call("/api/v1/users/login",{"email":email,"password":pw})["accessToken"]
bot=call("/api/v1/bots/name/ingestion-bot",tok=tok)
print(call("/api/v1/users/auth-mechanism/"+bot["botUser"]["id"],tok=tok)["config"]["JWTToken"])
PY
}

# ─── deploy: AI Agent Platform のデプロイ ──────────────────────────────────────
deploy() {
    local OVERLAY="${1:-dev}"
    _require git oc

    # 1 クラスタ構成は、Namespace と接続先が違う overlay を使う
    if [ "${TOPOLOGY:-multi}" = single ] && [ "$OVERLAY" = dev ]; then OVERLAY=single; fi
    echo -e "${BLUE}=== AI Agent Platform デプロイ (overlay: ${OVERLAY}) ===${RESET}"

    _sync_repo

    # ── vLLM エンドポイント取得 ──
    # NOTE: .status.url はポート番号を含まない (例: http://host)。
    # predictor Service は headless (ClusterIP: None) のためポート変換されず、
    # ポート省略時のデフォルト80番では Connection refused になる。
    # ポート込みの .status.address.url (例: http://host:8080) を使うこと。
    local VLLM_URL
    if [ -n "${LLM_API_BASE_URL:-}" ]; then
        # 外部 LLM API (例: DeepSeek https://api.deepseek.com / model deepseek-flash)
        # → vLLM の探索はせず、API キーを Secret(llm-api-key) に保存する
        [ -n "${LLM_API_KEY:-}" ] || { echo -e "${RED}LLM_API_KEY が未設定です (export LLM_API_KEY=...)${RESET}" >&2; return 1; }
        VLLM_URL="${LLM_API_BASE_URL}"
        MODEL_DISPLAY_NAME="${LLM_MODEL:-deepseek-flash}"
        echo -e "${GREEN}  外部 LLM API: ${VLLM_URL} / model=${MODEL_DISPLAY_NAME}${RESET}"
    elif oc get svc vllm-qwen3-32b -n "${MODEL_NAMESPACE}" &>/dev/null; then
        # openshift/vllm-qwen3-32b.yaml (aiagent.sh vllm) の素の vLLM
        VLLM_URL="http://vllm-qwen3-32b.${MODEL_NAMESPACE}.svc.cluster.local:8000/v1"
        MODEL_DISPLAY_NAME="qwen3-32b"
        echo -e "${GREEN}  vLLM (Qwen3-32B): ${VLLM_URL}${RESET}"
    else
    VLLM_URL=$(oc get inferenceservice "${MODEL_DISPLAY_NAME}" \
        -n "${MODEL_NAMESPACE}" \
        -o jsonpath='{.status.address.url}' 2>/dev/null || echo "")

    if [ -z "${VLLM_URL}" ]; then
        echo -e "${YELLOW}⚠ vLLM InferenceService が見つかりません。${RESET}"
        if [ "${ASSUME_YES:-}" = "1" ]; then
            echo -e "${RED}vLLM が見つかりません。先に ./script/aiagent.sh vllm を実行するか LLM_API_BASE_URL を指定してください${RESET}" >&2; return 1
        fi
        read -rp "VLLM_BASE_URL を手動入力してください (例: https://qwen3-8b.apps.xxx.com): " VLLM_URL
    else
        VLLM_URL="${VLLM_URL}/v1"
        echo -e "${GREEN}  vLLM URL: ${VLLM_URL}${RESET}"
    fi
    fi

    # ── Secret の作成 ──
    echo -e "${BLUE}[1/6] Secret を作成中...${RESET}"

    # PostgreSQL パスワード
    local PG_PASSWORD
    if [ -n "${POSTGRESQL_PASSWORD:-}" ]; then
        PG_PASSWORD="${POSTGRESQL_PASSWORD}"
    elif oc get secret postgresql-secret -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
        # 既存 DB のパスワードと食い違わないよう既存 Secret を再利用
        PG_PASSWORD="$(oc get secret postgresql-secret -n "${AI_AGENT_NAMESPACE}" -o jsonpath='{.data.password}' | base64 -d)"
    elif [ "${ASSUME_YES:-}" = "1" ]; then
        # tr </dev/urandom | head は、pipefail で SIGPIPE (141) になり、何も出さずに終了する
        PG_PASSWORD="$(python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters+string.digits) for _ in range(24)), end="")')"
        echo -e "${GREEN}  PostgreSQL パスワードを自動生成しました (Secret postgresql-secret に保存)${RESET}"
    else
        read -rsp "PostgreSQL パスワードを入力してください: " PG_PASSWORD
        echo ""
    fi

    # OpenMetadata JWT トークン
    local OM_TOKEN
    if [ -n "${OPENMETADATA_JWT_TOKEN:-}" ]; then
        OM_TOKEN="${OPENMETADATA_JWT_TOKEN}"
    elif OM_TOKEN="$(_fetch_om_jwt)" && [ -n "${OM_TOKEN}" ]; then
        echo -e "${GREEN}  OpenMetadata の ingestion-bot JWT を自動取得しました${RESET}"
    elif [ "${ASSUME_YES:-}" = "1" ]; then
        echo -e "${YELLOW}  ⚠ OpenMetadata JWT を取得できず dummy-token を使用 (後で openmetadata-secret を更新してください)${RESET}"
        OM_TOKEN="dummy-token"
    else
        read -rsp "OpenMetadata JWT トークンを入力してください (未取得の場合は Enter): " OM_TOKEN
        echo ""
        OM_TOKEN="${OM_TOKEN:-dummy-token}"
    fi

    oc project "${AI_AGENT_NAMESPACE}"

    oc create secret generic postgresql-secret \
        --from-literal=password="${PG_PASSWORD}" \
        -n "${AI_AGENT_NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -

    oc create secret generic agent-db-secret \
        --from-literal=url="postgresql://postgres:${PG_PASSWORD}@postgresql:5432/agentdb" \
        -n "${AI_AGENT_NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -

    oc create secret generic openmetadata-secret \
        --from-literal=jwt-token="${OM_TOKEN}" \
        -n "${AI_AGENT_NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -

    # business-api の Keycloak クライアントシークレット。setup() の
    # provision_keycloak() で作成したクライアントの secret と値を一致させる必要が
    # ある (不一致だと business-api が起動時に client_secret_basic 認証で失敗する)。
    # 未指定時のデフォルト値 "dev-client-secret" は provision_keycloak() 側の
    # デフォルトと揃えてある。
    oc create secret generic keycloak-secret \
        --from-literal=client-secret="${KEYCLOAK_CLIENT_SECRET:-dev-client-secret}" \
        -n "${AI_AGENT_NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -

    oc create secret generic llm-api-key --from-literal=api-key="${LLM_API_KEY:-not-needed}" \
        -n "${AI_AGENT_NAMESPACE}" --dry-run=client -o yaml | oc apply -f - >/dev/null
    echo -e "${GREEN}  → Secret を作成しました${RESET}"

    # ── ConfigMap の vLLM URL 上書き ──
    echo -e "${BLUE}[2/6] vLLM URL を ConfigMap に設定中...${RESET}"
    oc create configmap ai-agent-vllm-config \
        --from-literal=vllm-base-url="${VLLM_URL}" \
        --from-literal=vllm-model-name="${MODEL_DISPLAY_NAME}" \
        -n "${AI_AGENT_NAMESPACE}" \
        --dry-run=client -o yaml | oc apply -f -
    echo -e "${GREEN}  → ConfigMap (ai-agent-vllm-config) を作成しました${RESET}"

    # ── Kafka 接続確認 (Skupper 経由のためデプロイ不要) ──
    echo -e "${BLUE}[3/6] Skupper Kafka 接続確認...${RESET}"
    if oc get service shop-cluster-kafka-bootstrap -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
        echo -e "${GREEN}  → Skupper 仮想 Service (shop-cluster-kafka-bootstrap): 確認済み ✓${RESET}"
    else
        echo -e "${YELLOW}  ⚠ shop-cluster-kafka-bootstrap Service が見つかりません。${RESET}"
        echo -e "${YELLOW}    Skupper リンクが未確立の可能性があります。デプロイは続行しますが、${RESET}"
        echo -e "${YELLOW}    Kafka 接続が必要な機能は Skupper 接続後に動作します。${RESET}"
    fi

    _wait_builder_sa || return 1

    # ── Kustomize overlay 適用 ──
    echo -e "${BLUE}[4/7] Kustomize overlay (${OVERLAY}) を適用中...${RESET}"
    if ! command -v kustomize &>/dev/null; then
        echo -e "${YELLOW}  kustomize が見つかりません。oc kustomize を使用します${RESET}"
        oc apply -k "${PLATFORM_DIR}/deployment/kustomize/overlays/${OVERLAY}"
    else
        kustomize build "${PLATFORM_DIR}/deployment/kustomize/overlays/${OVERLAY}" \
            | oc apply -f -
    fi
    echo -e "${GREEN}  → Kustomize (${OVERLAY}) を適用しました${RESET}"

    # A/B/C の Kafka (AWS ELB) への 9094 の許可 (NetworkPolicy ai-agent-kafka-egress) は、ELB の IP が数日で変わるため
    # git に書かず、script/refresh-kafka-egress.sh が管理する。今の IP を反映し、定期更新の CronJob も入れる。
    # サイトの kubeconfig が無いなど、失敗しても、デプロイは止めない (後で単独で実行できる)。
    if [ "${TOPOLOGY:-multi}" != single ] && [ -x "${SCRIPT_DIR}/refresh-kafka-egress.sh" ]; then
        if INSTALL_CRON=1 AI_AGENT_NAMESPACE="${AI_AGENT_NAMESPACE}" "${SCRIPT_DIR}/refresh-kafka-egress.sh" >/dev/null 2>&1; then
            echo -e "${GREEN}  → Kafka (9094) の送信許可を更新し、定期更新 (kafka-egress-refresh) を入れました${RESET}"
        else
            echo -e "${YELLOW}  Kafka (9094) の送信許可の更新に失敗しました。後で ./script/refresh-kafka-egress.sh を実行してください${RESET}"
        fi
    fi

    # kustomize は mcp-server 等を quay.io の :latest に戻すことがある。内部レジストリに
    # :dev イメージ (build-agent / Tekton が作る) があるものは、そちらを参照させる
    local _c
    for _c in ai-agent-orchestrator mcp-server business-api; do
        if oc get istag "${_c}:dev" -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
            oc set image "deployment/${_c}" "*=image-registry.openshift-image-registry.svc:5000/${AI_AGENT_NAMESPACE}/${_c}:dev" -n "${AI_AGENT_NAMESPACE}" >/dev/null 2>&1 || true
        fi
    done

    # API キー (素の vLLM では "not-needed") を VLLM_API_KEY として注入 (冪等)
    if ! oc get deployment ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -qw VLLM_API_KEY; then
        oc patch deployment ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" --type json \
            -p '[{"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"VLLM_API_KEY","valueFrom":{"secretKeyRef":{"name":"llm-api-key","key":"api-key"}}}}]' >/dev/null
        echo -e "${GREEN}  → VLLM_API_KEY を llm-api-key Secret から注入しました${RESET}"
    fi

    # ── Route ホスト名を使って外部 URL 系の env/ConfigMap を上書き ──
    # (business-api-config はビルド時点で自身の Route
    #  ホスト名が分からないため空文字のまま。Route 作成後にここで実際の値を注入する)
    echo -e "${BLUE}[5/7] 外部 URL (Keycloak/OpenMetadata/RHDH 等) を設定中...${RESET}"
    local elapsed=0
    while [ $elapsed -lt 60 ]; do
        oc get route ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" &>/dev/null \
            && oc get route business-api -n "${AI_AGENT_NAMESPACE}" &>/dev/null \
            && break
        sleep 5
        elapsed=$((elapsed + 5))
    done

    local AI_AGENT_HOST BUSINESS_API_HOST KEYCLOAK_HOST OPENMETADATA_HOST_EXT RHDH_HOST
    AI_AGENT_HOST=$(oc get route ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    BUSINESS_API_HOST=$(oc get route business-api -n "${AI_AGENT_NAMESPACE}" -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    KEYCLOAK_HOST=$(oc get route keycloak -n keycloak -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    if [ -z "${KEYCLOAK_HOST}" ]; then
        # Route 名が "keycloak" 固定とは限らない (RHBK Operator が生成する
        # keycloak-ingress-xxxxx のようなランダムサフィックス付き名前の場合がある)
        KEYCLOAK_HOST=$(oc get route -n keycloak -o jsonpath='{.items[0].spec.host}' 2>/dev/null || echo "")
    fi
    OPENMETADATA_HOST_EXT=$(oc get route om-proxy -n openmetadata -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    RHDH_HOST=$(oc get route backstage-developer-hub -n quarkusdroneshop-rhdh -o jsonpath='{.spec.host}' 2>/dev/null || echo "")

    # business-api はサーバー側の OIDC トークン検証用のため、外部 Route ではなく
    # クラスター内部の Keycloak Service を使う。
    # NOTE: Keycloak CR は httpEnabled: false のため 8080(HTTP) は接続不可
    # (connection timeout, 2026-07-22 sandbox39 で確認済み)。8443(HTTPS) のみ
    # keycloak-network-policy で内部到達可能。
    oc patch configmap business-api-config -n "${AI_AGENT_NAMESPACE}" --type merge \
        -p '{"data":{"keycloak-url":"https://keycloak.keycloak.svc.cluster.local:8443"}}' >/dev/null 2>&1 \
        && echo -e "${GREEN}  → business-api-config の keycloak-url を設定しました${RESET}" \
        || echo -e "${YELLOW}  ⚠ business-api-config が見つからずスキップ${RESET}"

    # Keycloak の OIDC discovery document は内部 Service 経由で取得しても
    # issuer/jwks_uri 等が外部 Route ホスト名を返す (split-horizon)。
    # 外部ホストは Pod ネットワークから到達不可なため、discovery を無効化して
    # 全パスを内部 Keycloak 基準の相対パスで固定する
    # (2026-07-22 sandbox39 で診断・修正済み)。
    if oc get deployment business-api -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
        oc set env deployment/business-api -n "${AI_AGENT_NAMESPACE}" \
            QUARKUS_OIDC_TLS_VERIFICATION=none \
            QUARKUS_OIDC_DISCOVERY_ENABLED=false \
            QUARKUS_OIDC_AUTHORIZATION_PATH=/protocol/openid-connect/auth \
            QUARKUS_OIDC_TOKEN_PATH=/protocol/openid-connect/token \
            QUARKUS_OIDC_JWKS_PATH=/protocol/openid-connect/certs \
            QUARKUS_OIDC_USER_INFO_PATH=/protocol/openid-connect/userinfo \
            QUARKUS_OIDC_END_SESSION_PATH=/protocol/openid-connect/logout \
            QUARKUS_OIDC_INTROSPECTION_PATH=/protocol/openid-connect/token/introspect >/dev/null
        echo -e "${GREEN}  → business-api の OIDC discovery 無効化 env を設定しました${RESET}"
    else
        echo -e "${YELLOW}  ⚠ business-api Deployment がまだ無いため OIDC env 設定をスキップ${RESET}"
    fi

    # ── Tekton タスク・パイプラインをデプロイ ──
    echo -e "${BLUE}[6/7] Tekton タスク / パイプラインをデプロイ中...${RESET}"
    oc new-project "${CICD_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  Namespace ${CICD_NAMESPACE} は既に存在します${RESET}"

    # pipeline SA によるイメージビルド (別 namespace の internal registry への push) には
    # system:image-builder ロールが必要 (2026-07-21 sandbox39 で確認済み)
    oc adm policy add-role-to-user system:image-builder \
        "system:serviceaccount:${CICD_NAMESPACE}:pipeline" \
        -n "${AI_AGENT_NAMESPACE}" >/dev/null 2>&1 \
        && echo -e "${GREEN}  → pipeline SA に image-builder ロールを付与しました${RESET}" \
        || echo -e "${YELLOW}  ⚠ image-builder ロール付与に失敗 (既に付与済みの可能性)${RESET}"

    # 各パイプラインの tag-dev タスク (oc tag でコミットSHAタグを :dev へ付け替える) は
    # imagestreams の get/update が必要だが、system:image-builder には create しか
    # 含まれておらず不十分 (2026-07-24 sandbox242 の新規クラスタで
    # "cannot get resource imagestreams" により失敗するのを確認済み)。
    # edit ロールを追加で付与する。
    oc adm policy add-role-to-user edit \
        "system:serviceaccount:${CICD_NAMESPACE}:pipeline" \
        -n "${AI_AGENT_NAMESPACE}" >/dev/null 2>&1 \
        && echo -e "${GREEN}  → pipeline SA に edit ロールを付与しました (tag-dev 用)${RESET}" \
        || echo -e "${YELLOW}  ⚠ edit ロール付与に失敗 (既に付与済みの可能性)${RESET}"

    # internal registry への push 用 docker-registry Secret
    # (TriggerTemplate の workspace が参照する固定名: internal-registry-credentials)
    if ! oc get secret internal-registry-credentials -n "${CICD_NAMESPACE}" &>/dev/null; then
        local PIPELINE_SA_TOKEN
        PIPELINE_SA_TOKEN=$(oc create token pipeline -n "${CICD_NAMESPACE}" --duration=24h 2>/dev/null || echo "")
        if [ -n "${PIPELINE_SA_TOKEN}" ]; then
            oc create secret docker-registry internal-registry-credentials \
                -n "${CICD_NAMESPACE}" \
                --docker-server="image-registry.openshift-image-registry.svc:5000" \
                --docker-username=pipeline \
                --docker-password="${PIPELINE_SA_TOKEN}" \
                --docker-email=unused@example.com >/dev/null 2>&1 \
                && echo -e "${GREEN}  → internal-registry-credentials Secret を作成しました${RESET}"
        else
            echo -e "${YELLOW}  ⚠ pipeline SA トークン取得に失敗、internal-registry-credentials 未作成${RESET}"
        fi
    else
        echo -e "${GREEN}  → internal-registry-credentials Secret は既に存在します${RESET}"
    fi

    # business-api-build-pipeline の Maven キャッシュ用 PVC
    if ! oc get pvc maven-cache-pvc -n "${CICD_NAMESPACE}" &>/dev/null; then
        oc apply -f - <<EOF >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: maven-cache-pvc
  namespace: ${CICD_NAMESPACE}
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 2Gi
EOF
        echo -e "${GREEN}  → maven-cache-pvc を作成しました${RESET}"
    else
        echo -e "${GREEN}  → maven-cache-pvc は既に存在します${RESET}"
    fi

    echo -e "${BLUE}  Tekton (Pipelines Operator) の起動を待機中...${RESET}"
    local _t=0
    until oc get crd triggertemplates.triggers.tekton.dev &>/dev/null \
        && [ -n "$(oc get endpoints tekton-pipelines-webhook -n openshift-pipelines -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null)" ]; do
        _t=$((_t+1)); [ "${_t}" -gt 60 ] && { echo -e "${YELLOW}  ⚠ Tekton が起動しません。CI リソースの適用をスキップします${RESET}"; break; }
        sleep 10
    done
    oc apply -f "${PLATFORM_DIR}/deployment/tekton/tasks/" -n "${CICD_NAMESPACE}" || echo -e "${YELLOW}  ⚠ Tekton tasks の適用に失敗 (後で再実行してください)${RESET}"
    oc apply -f "${PLATFORM_DIR}/deployment/tekton/pipelines/" -n "${CICD_NAMESPACE}" || echo -e "${YELLOW}  ⚠ Tekton pipelines の適用に失敗 (後で再実行してください)${RESET}"
    oc apply -f "${PLATFORM_DIR}/deployment/tekton/triggers/" -n "${CICD_NAMESPACE}" || echo -e "${YELLOW}  ⚠ Tekton triggers の適用に失敗 (後で再実行してください)${RESET}"
    echo -e "${GREEN}  → Tekton リソースを適用しました${RESET}"

    # ── Prometheus 監視ルール ──
    echo -e "${BLUE}[7/7] 監視ルール (PrometheusRule) を適用中...${RESET}"
    oc apply -f "${PLATFORM_DIR}/deployment/monitoring/prometheus-rules.yaml" \
        -n "${AI_AGENT_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  ⚠ PrometheusRule の適用をスキップ (monitoring.coreos.com CRD が未インストール)${RESET}"

    # ── Route から URL を取得して表示 ──
    echo -e "${BLUE}  AI Agent Route の起動を待機中...${RESET}"
    local elapsed=0
    while [ $elapsed -lt 120 ]; do
        if oc get route ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
            break
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    local AGENT_URL
    AGENT_URL=$(oc get route ai-agent-orchestrator \
        -n "${AI_AGENT_NAMESPACE}" \
        -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    local BIZ_URL
    BIZ_URL=$(oc get route business-api \
        -n "${AI_AGENT_NAMESPACE}" \
        -o jsonpath='{.spec.host}' 2>/dev/null || echo "")

    echo ""
    echo -e "${GREEN}========================================${RESET}"
    if [ "${USING_LOCAL}" = 1 ] && [ "${BUILD_IMAGES:-1}" = 1 ]; then
        echo -e "${BLUE}  ローカルソースから各イメージをビルドします (BUILD_IMAGES=0 でスキップ)${RESET}"
        build_agent || echo -e "${YELLOW}  ⚠ イメージのビルドに失敗しました。./script/aiagent.sh build-agent を再実行してください${RESET}"
    fi
    echo -e "${GREEN}デプロイ完了 (overlay: ${OVERLAY})${RESET}"
    echo -e "${GREEN}========================================${RESET}"
    [ -n "${AGENT_URL}" ] && echo -e "${GREEN}AI Agent API : https://${AGENT_URL}${RESET}"
    [ -n "${BIZ_URL}"   ] && echo -e "${GREEN}Business API : https://${BIZ_URL}${RESET}"
    echo ""
    echo -e "${YELLOW}Pod 起動確認: oc get pod -n ${AI_AGENT_NAMESPACE} -w${RESET}"
    echo -e "${YELLOW}ログ確認    : ./script/aiagent.sh logs${RESET}"
}

# ─── deploy-latest: ai-agent-cicd パイプラインが最後にビルドしたイメージのみを
# ai-agent-orchestrator Deployment に反映する ──────────────────────────────────
# NOTE: `deploy` (oc apply -k overlays/dev) は kustomization.yaml が image tag を
# 常に "dev" に固定しているため、内部レジストリの "dev" ImageStreamTag を
# 更新しない限りパイプラインの最新ビルドを拾わない。またDeploymentのcontainers
# 配列全体を丸ごと置き換えるパッチ(type=merge)を使うと env/ports/resources/probes
# が消える事故になることを実際に確認済みのため、image フィールドだけをJSON Patch
# (type=json) で更新する。
deploy_latest_image() {
    _require oc

    echo -e "${BLUE}=== ai-agent-orchestrator: 最新ビルドイメージのみデプロイ ===${RESET}"

    if ! oc get deployment ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" &>/dev/null; then
        echo -e "${RED}エラー: Deployment ai-agent-orchestrator が ${AI_AGENT_NAMESPACE} に見つかりません。${RESET}" >&2
        echo -e "${YELLOW}先に './script/aiagent.sh deploy' を実行してください。${RESET}" >&2
        exit 1
    fi

    # ai-agent-cicd パイプラインは各ビルドを "dev" とは別に、コミットSHAをタグ名
    # としてイメージストリームへ push する ("dev" タグ自体はkustomizeが上書きし
    # 続ける可変ポインタのため除外する)。タグの作成日時で最新を判定する。
    local LATEST_TAG
    LATEST_TAG=$(oc get imagestream ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" \
        -o jsonpath='{range .status.tags[*]}{.tag}{"\t"}{.items[0].created}{"\n"}{end}' 2>/dev/null \
        | grep -v '^dev\s' \
        | sort -t $'\t' -k2 -r \
        | head -1 \
        | cut -f1)

    if [ -z "${LATEST_TAG}" ]; then
        echo -e "${RED}エラー: ai-agent-orchestrator イメージストリームに ('dev' 以外の) タグが見つかりません。${RESET}" >&2
        echo -e "${YELLOW}ai-agent-cicd パイプラインが少なくとも1回成功している必要があります。${RESET}" >&2
        exit 1
    fi

    local IMAGE="image-registry.openshift-image-registry.svc:5000/${AI_AGENT_NAMESPACE}/ai-agent-orchestrator:${LATEST_TAG}"
    echo -e "${GREEN}  最新ビルド: ${LATEST_TAG}${RESET}"
    echo -e "${BLUE}  image: ${IMAGE}${RESET}"

    oc patch deployment ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" \
        --type=json \
        -p "[{\"op\": \"replace\", \"path\": \"/spec/template/spec/containers/0/image\", \"value\": \"${IMAGE}\"}]"

    echo -e "${BLUE}ロールアウト待機中...${RESET}"
    oc rollout status deployment/ai-agent-orchestrator -n "${AI_AGENT_NAMESPACE}" --timeout=180s

    echo -e "${GREEN}デプロイ完了: ai-agent-orchestrator は ${LATEST_TAG} で稼働中${RESET}"
}

# ─── deploy-prod: 本番デプロイ ─────────────────────────────────────────────────
deploy_prod() {
    echo -e "${RED}⚠ 本番環境へのデプロイを実行します。${RESET}"
    _ask_yes PROD_CONFIRM "本当に本番 (prod) へデプロイしますか？(yes/no): "
    if [ "${PROD_CONFIRM}" != "yes" ]; then
        echo -e "${YELLOW}処理を中断しました。${RESET}"
        exit 0
    fi
    deploy "prod"
}

# ─── status: 全コンポーネントの状態確認 ────────────────────────────────────────
status() {
    echo -e "${CYAN}=== Datamesh AI Agent Platform — 状態確認 ===${RESET}"
    echo ""

    echo -e "${BLUE}── AI Agent Platform (${AI_AGENT_NAMESPACE}) ──${RESET}"
    oc get pod,svc,route,pvc -n "${AI_AGENT_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  Namespace ${AI_AGENT_NAMESPACE} が見つかりません${RESET}"
    echo ""

    echo -e "${BLUE}── vLLM InferenceService (${MODEL_NAMESPACE}) ──${RESET}"
    oc get inferenceservice -n "${MODEL_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  InferenceService が見つかりません${RESET}"
    echo ""

    echo -e "${BLUE}── Kafka (${AI_AGENT_NAMESPACE}) ──${RESET}"
    oc get kafka,kafkatopic -n "${AI_AGENT_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  Kafka リソースが見つかりません${RESET}"
    echo ""

    echo -e "${BLUE}── Tekton PipelineRun (${CICD_NAMESPACE}) ──${RESET}"
    oc get pipelinerun -n "${CICD_NAMESPACE}" 2>/dev/null \
        || echo -e "${YELLOW}  PipelineRun が見つかりません${RESET}"
    echo ""

    # AI Agent の URL を表示
    local AGENT_URL
    AGENT_URL=$(oc get route ai-agent-orchestrator \
        -n "${AI_AGENT_NAMESPACE}" \
        -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    if [ -n "${AGENT_URL}" ]; then
        echo -e "${GREEN}AI Agent API  : https://${AGENT_URL}${RESET}"
        echo -e "${CYAN}Health チェック: https://${AGENT_URL}/health${RESET}"
        echo -e "${CYAN}Chat エンドポイント: https://${AGENT_URL}/api/v1/chat${RESET}"
        echo -e "${CYAN}API Docs      : https://${AGENT_URL}/docs${RESET}"
    fi
}

# ─── logs: AI Agent のログ表示 ─────────────────────────────────────────────────
logs() {
    local TAIL="${2:-100}"
    echo -e "${BLUE}=== AI Agent Orchestrator ログ (最新 ${TAIL} 行) ===${RESET}"

    local POD
    POD=$(oc get pod -n "${AI_AGENT_NAMESPACE}" \
        -l app=ai-agent-orchestrator \
        --no-headers 2>/dev/null \
        | grep "Running" | head -1 | awk '{print $1}')

    if [ -z "${POD}" ]; then
        echo -e "${YELLOW}⚠ 実行中の AI Agent Pod が見つかりません${RESET}"
        echo -e "${YELLOW}  oc get pod -n ${AI_AGENT_NAMESPACE} で確認してください${RESET}"
        return 0
    fi

    echo -e "${GREEN}Pod: ${POD}${RESET}"
    oc logs "${POD}" -n "${AI_AGENT_NAMESPACE}" --tail="${TAIL}" -f
}

# ─── cleanup: 全リソースの削除 ─────────────────────────────────────────────────
cleanup() {
    echo -e "${RED}=== AI Agent Platform クリーンアップ ===${RESET}"
    echo -e "${YELLOW}以下の Namespace を削除します:${RESET}"
    echo -e "  - ${AI_AGENT_NAMESPACE}"
    echo -e "  - ${CICD_NAMESPACE}"
    echo ""
    _ask_yes CLEANUP_CONFIRM "続行しますか？(yes/no): "
    if [ "${CLEANUP_CONFIRM}" != "yes" ]; then
        echo -e "${YELLOW}処理を中断しました。${RESET}"
        exit 0
    fi

    echo -e "${BLUE}Kafka リソースのファイナライザーを削除中...${RESET}"
    for topic in $(oc get kafkatopics.kafka.strimzi.io \
        -n "${AI_AGENT_NAMESPACE}" -o name 2>/dev/null); do
        oc patch "${topic}" -n "${AI_AGENT_NAMESPACE}" \
            --type=merge -p '{"metadata":{"finalizers":[]}}' 2>/dev/null || true
    done

    echo -e "${BLUE}Tekton リソースを削除中...${RESET}"
    oc delete project "${CICD_NAMESPACE}" \
        --force --grace-period=0 2>/dev/null || true

    echo -e "${BLUE}AI Agent Platform を削除中...${RESET}"
    oc delete all --all -n "${AI_AGENT_NAMESPACE}" \
        --force --grace-period=0 2>/dev/null || true

    _ask_yes DELETE_NS "Namespace 自体も削除しますか？(yes/no): "
    if [ "${DELETE_NS}" = "yes" ]; then
        oc delete project "${AI_AGENT_NAMESPACE}" \
            --force --grace-period=0 2>/dev/null || true
        echo -e "${GREEN}Namespace ${AI_AGENT_NAMESPACE} を削除しました${RESET}"
    fi

    # クローンしたリポジトリを削除
    if [ -d "${PLATFORM_DIR}" ] && [ "${USING_LOCAL}" != 1 ]; then
        _ask_yes DELETE_REPO "クローンしたリポジトリ (${PLATFORM_DIR}) も削除しますか？(yes/no): "
        if [ "${DELETE_REPO}" = "yes" ]; then
            rm -rf "${PLATFORM_DIR}"
            echo -e "${GREEN}  → リポジトリを削除しました${RESET}"
        fi
    fi

    echo -e "${GREEN}クリーンアップ完了${RESET}"
}

# =============================================================================
# Step 3: ディスパッチ
# =============================================================================

case "$1" in
    setup)         setup               ;;
    vllm)          vllm                ;;
    gemma)         gemma               ;;
    build-agent)   build_agent         ;;
    keycloak)      provision_keycloak  ;;
    mm2-tokens)    mm2_tokens          ;;
    deploy)        deploy "dev"        ;;
    deploy-prod)   deploy_prod         ;;
    deploy-latest) deploy_latest_image ;;
    status)        status              ;;
    logs)          logs "$@"           ;;
    cleanup)       cleanup             ;;
esac
