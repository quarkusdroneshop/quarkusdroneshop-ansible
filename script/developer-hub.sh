#!/bin/bash
# =============================================================================
# Script Name: developer-hub.sh
# Description: This script sets up the developer-hub image and application skeleton.
# Author: Noriaki Mushino
# Date Created: 2025-03-30
# Last Modified: 2026-07-18
# Version: 2.3
#
# Usage:
#   ./script/developer-hub.sh setup           - To setup the environment.
#   ./script/developer-hub.sh deploy          - To deploy the application.
#   ./script/developer-hub.sh keycloak        - To setup Keycloak realm/client/user for RHDH.
#   ./script/developer-hub.sh regithubtoken    - Reissuing a GitHub token.
#   ./script/developer-hub.sh target-token <domain> - Create persistent SA token for target cluster.
#   ./script/developer-hub.sh system-token          - Create SA tokens for a/b/c-cluster and update secrets.
#   ./script/developer-hub.sh cleanup         - To delete the application.
#   ./script/developer-hub.sh customimage     - The creation of a customised RHDH image.
#   ./script/developer-hub.sh resetcustombuild - Reset and rebuild the custom RHDH image from scratch.
#   ./script/developer-hub.sh customimage-21   - Build a Developer Hub 2.1 based image as rhdh-hub-custom:2.1 (does not touch :latest).
#   ./script/developer-hub.sh update-plugin    - Rebuild test-report/data-catalog/kafka-topic-request-scaffolder-actions/skupper-console plugins, update integrity hashes, restart RHDH. (RHDH 1.10 only)
#   ./script/developer-hub.sh update-plugin-21 - Same for RHDH 2.1: builds 2.1-format plugins + rhdh-hub-custom:2.1, updates integrity in dynamic-plugins-rhdh-2.1.yaml, applies it, restarts RHDH. Use this on the 2.1 cluster.
#
# Prerequisites:
#   - OpenShift CLI (oc) is installed and configured
#   - figlet is installed and configured
#   - The corepack, yarn and node commands can be executed
#   - User is logged into OpenShift
#   - The Test was conducted on MacOS
#
# 構築順序 (新規サイトでの初回セットアップ):
#   1. ./script/developer-hub.sh setup         - RHDH Operator 用 namespace/Operator を準備
#   2. ./script/developer-hub.sh customimage-21 - カスタム RHDH 2.1 イメージをビルド (setup 完了後、初回は必須)
#   3. ./script/developer-hub.sh deploy         - customimage-21 で作成した rhdh-hub-custom:2.1 を使ってデプロイ
#   以降、プラグインのソースを変更した場合のみ:
#   4. ./script/developer-hub.sh update-plugin  - プラグイン再ビルド + RHDH 再起動 (setup/deploy 済みであること前提)
#
# =============================================================================

set -euo pipefail

RHDH_NAMESPACE="quarkusdroneshop-rhdh"
OM_NAMESPACE="openmetadata"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# script/ から見たリポジトリルート（openshift/ などはここ基準）
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# 非対話実行用ヘルパー (ASSUME_YES=1 等で read をスキップ)
source "${SCRIPT_DIR}/lib/noninteractive.sh"
source "${SCRIPT_DIR}/lib/backup-dir.sh"
source "${SCRIPT_DIR}/lib/scaffolder-secret.sh"

# 色を変数に格納
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"

usage() {
    echo -e "${YELLOW}使用方法:${RESET}"
    echo "  $0 setup                     環境セットアップ"
    echo "  $0 deploy                    アプリケーションのデプロイ (backup-dh-export/rhdh のダンプも、1 回だけ復元)"
    echo "  $0 restore                   backup-dh-export/rhdh のダンプを復元"
    echo "  $0 keycloak                  RHDH 用 Keycloak realm/client/user セットアップ"
    echo "  $0 pipeline                  Pipeline (Tekton) セットアップ"
    echo "  $0 regithubtoken             GitHub トークンの再発行"
    echo "  $0 target-token <domain>     ターゲットクラスターの永続トークンを作成"
    echo "  $0 system-token              a/b/c-cluster の SA トークンを取得して secrets を更新"
    echo "  $0 customimage               カスタム RHDH イメージの作成"
    echo "  $0 resetcustombuild          カスタム RHDH イメージのリセット・再ビルド"
    echo "  $0 customimage-21            RHDH 2.1 ベースのカスタムイメージ(rhdh-hub-custom:2.1)を作成 (:latest は変更しない)"
    echo "  $0 update-plugin             test-report/data-catalog/kafka-topic-request-scaffolder-actions/skupper-console プラグインの再ビルド"
    echo "  $0 update-plugin-21          【RHDH 2.1 本番用】プラグインを 2.1 形式で再ビルド → rhdh-hub-custom:2.1 → integrity 更新 (2.1 版 yaml) → 反映・再起動"
    echo "  $0 cleanup                   アプリケーションの削除"
}

# =============================================================================
# Step 1: コマンド検証（無効なら即終了）
# =============================================================================

case "${1:-}" in
    setup|deploy|restore|keycloak|pipeline|regithubtoken|customimage|customimage-21|resetcustombuild|update-plugin|update-plugin-21|target-token|system-token|cleanup) ;;
    *)
        echo -e "${RED}無効なコマンドです: ${1:-（引数なし）}${RESET}"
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

DOMAIN_NAME=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' | cut -d'.' -f2-)

# ドメインの確認（update-plugin はドメイン確認不要のためスキップ）
echo -e "${YELLOW}Domain Name: $DOMAIN_NAME${RESET}"
echo -e "-------------------------------------------"
if [ "${1:-}" != "update-plugin" ] && [ "${1:-}" != "update-plugin-21" ]; then
    _ask_yes DOMAIN_CONFREM "指定されたドメインで間違いないですか？(yes/no): "
    if [ "$DOMAIN_CONFREM" != "yes" ]; then
        echo -e "${RED}処理を中断します。${RESET}"
        exit 1
    fi
fi

# secrets-rhdh が指すDBパスワードと、PostgreSQL Operator (Backstage CR) が
# 実際に生成したパスワードが一致しているかを確認する。
# 一致していないと backstage-backend が "password authentication failed" で
# クラッシュループするため、デプロイ直後に検知できるようにする。
# 値そのものは画面に出力せず、一致/不一致の判定のみ行う。
_check_db_password_match() {
    local psql_secret="backstage-psql-secret-developer-hub"
    local rhdh_secret="secrets-rhdh"

    echo -e "${BLUE}DBパスワードの整合性を確認中...${RESET}"

    local psql_pw_b64=""
    for i in $(seq 1 12); do
        psql_pw_b64="$(oc get secret "$psql_secret" -n "$RHDH_NAMESPACE" \
            -o jsonpath='{.data.POSTGRES_PASSWORD}' 2>/dev/null || true)"
        [ -n "$psql_pw_b64" ] && break
        sleep 5
    done

    if [ -z "$psql_pw_b64" ]; then
        echo -e "${YELLOW}  → ${psql_secret} がまだ作成されていないためスキップします(Operatorのプロビジョニング待ちの可能性があります)${RESET}"
        return 0
    fi

    local rhdh_pw_b64
    rhdh_pw_b64="$(oc get secret "$rhdh_secret" -n "$RHDH_NAMESPACE" \
        -o jsonpath='{.data.APP_CONFIG_backend_database_connection_password}' 2>/dev/null || true)"

    if [ -z "$rhdh_pw_b64" ]; then
        # secrets-rhdh.yaml には意図的にこのキーを含めていない (ハードコードした
        # 固定値を git 管理すると、oc apply のたびに実パスワードへ巻き戻ってしまう
        # 過去のクラッシュループ事故があったため)。そのため oc apply 直後は
        # このキーが存在せず、以前はここで無条件スキップしていたが、それだと
        # 新規クラスタでは一度もキーが作られないまま (backend.database の
        # 別経路 ${POSTGRES_PASSWORD} 参照が効かない構成だと) 認証エラーで
        # クラッシュループしうる。ライブの Secret オブジェクトにのみ (YAMLには
        # 書き戻さない) 実パスワードを追記して初期化する。
        echo -e "${YELLOW}  → ${rhdh_secret} に DBパスワードのキーが無いため、実パスワードで新規作成します...${RESET}"
    elif [ "$psql_pw_b64" == "$rhdh_pw_b64" ]; then
        echo -e "${GREEN}  → OK: DBパスワードは一致しています${RESET}"
        return 0
    else
        echo -e "${YELLOW}  ⚠ DBパスワードが一致していません。${rhdh_secret} を実パスワードへ自動修正します...${RESET}" >&2
        echo -e "${YELLOW}    (secrets-rhdh.yaml にハードコードされた既定値が oc apply で毎回上書きしてしまうため)${RESET}" >&2
    fi

    # add は対象キーが存在しなくても新規作成、既存でも上書きできる
    # (replace はキー不在時に失敗するため使えない)。
    oc patch secret "$rhdh_secret" -n "$RHDH_NAMESPACE" --type=json \
        -p="[{\"op\":\"add\",\"path\":\"/data/APP_CONFIG_backend_database_connection_password\",\"value\":\"${psql_pw_b64}\"}]"

    # 進行中のロールアウトが終わる前に再起動すると、起動中の 2 つの Pod が空の DB に同時にテーブルを作り、
    # 両方とも "relation ... already exists" で起動に失敗する (再起動もされない)。先に完了を待つ。
    # 時間内に終わらない (パスワード違いで起動できない等) 場合は、そのまま再起動する
    echo -e "${BLUE}  → 進行中のロールアウトの完了を待っています...${RESET}"
    oc rollout status deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout="${RHDH_PRE_RESTART_TIMEOUT:-8m}" \
        || echo -e "${YELLOW}  → 完了しないため、そのまま再起動します${RESET}"
    echo -e "${BLUE}  → ${rhdh_secret} を修正しました。backstage-developer-hub を再起動します...${RESET}"
    oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" 2>/dev/null || true
    echo -e "${GREEN}  → DBパスワードの自動修正が完了しました${RESET}"
}

# Backstage のマイグレーションのロック表は 1 行のはず。2 行以上あると、ロックを取れず、
# "MigrationLocked: Migration table is already locked" で、何度再起動しても起動しない。
# 余分な行 (ロックされていないもの) を消す。消したら 0、消すものが無ければ 1 を返す
_fix_migration_locks() {
    local script out
    # $( ) の中のヒアドキュメントは、macOS の bash 3.2 が読み誤るので、read で受ける
    read -r -d '' script <<'SH' || true
export PGPASSWORD="$POSTGRES_PASSWORD"
q() { psql -U "${PGUSER:-postgres}" -h 127.0.0.1 -Atc "$2" -d "$1" </dev/null; }
q postgres "select datname from pg_database where datname like 'backstage_plugin_%'" | while read -r d; do
    q "$d" "select tablename from pg_tables where schemaname='public' and tablename like '%migrations_lock'" | while read -r t; do
        r=$(q "$d" "delete from public.\"$t\" where is_locked=0 and index > (select min(index) from public.\"$t\")")
        if [ -n "$r" ] && [ "$r" != "DELETE 0" ]; then echo "$d $t: $r"; fi
    done
done
SH
    out=$(oc exec -n "$RHDH_NAMESPACE" backstage-psql-developer-hub-0 -- sh -c "$script") || return 1
    [ -n "$out" ] || return 1
    echo -e "${YELLOW}  → マイグレーションのロック表の余分な行を削除しました:${RESET}"
    echo "$out"
}

# ロールアウトを待つ。失敗したとき、原因がロック表の余分な行なら、消して再起動し、もう一度だけ待つ
_wait_rhdh_rollout() {
    oc rollout status deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout=900s && return 0
    _fix_migration_locks || return 1
    oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE"
    oc rollout status deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout=900s
}

# 2.1 の設定を 1.10 の Operator に適用すると、install-dynamic-plugins が CrashLoopBackOff になる。何も変える前に止める
# ── 作りたてのときは、起動を1回にする ──
# 起動した後でデータの復元やトークンの設定をすると、そのたびに再起動 (4〜5分) になる。
# 作りたてのときは、レプリカ 0 で作り、すべて入れてから、1回だけ起動する
_apply_backstage_held() {
    sed 's/^    replicas: 1$/    replicas: 0/' "$REPO_ROOT/openshift/developer-hub.yaml" | oc apply -f - -n "$RHDH_NAMESPACE"
}

_start_backstage() {
    local i
    oc patch backstage developer-hub -n "$RHDH_NAMESPACE" --type=merge -p '{"spec":{"application":{"replicas":1}}}'
    for i in $(seq 1 60); do
        [ "$(oc get deployment backstage-developer-hub -n "$RHDH_NAMESPACE" -o jsonpath='{.spec.replicas}')" = 1 ] && return 0
        sleep 5
    done
    oc scale deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --replicas=1
}

# secrets-rhdh の内容の目印 (値は出さない)。起動したときの目印を残しておき、同じなら再起動しない
_secrets_hash() { oc get secret secrets-rhdh -n "$RHDH_NAMESPACE" -o jsonpath='{.data}' 2>/dev/null | cksum | tr -d ' '; }
_booted_hash() { oc get secret secrets-rhdh -n "$RHDH_NAMESPACE" -o jsonpath='{.metadata.annotations.rhdh-booted-hash}' 2>/dev/null || true; }
_mark_booted() { oc annotate secret secrets-rhdh -n "$RHDH_NAMESPACE" --overwrite "rhdh-booted-hash=$(_secrets_hash)" >/dev/null || true; }

_restart_unless_booted() {
    if [ "$(_booted_hash)" = "$(_secrets_hash)" ]; then
        echo -e "${GREEN}設定は起動したときから変わっていないので、再起動しません${RESET}"
        return 0
    fi
    oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE"
}

_check_rhdh21_prereq() {
    local csv db_image
    csv=$(oc get csv -n rhdh-operator --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase 2>/dev/null \
        | awk '$1 ~ /^rhdh-operator\./ && $2 == "Succeeded" {print $1}' | head -1)
    case "$csv" in
        rhdh-operator.v2.1.*) ;;
        *)
            echo -e "${RED}エラー: Developer Hub Operator が 2.1 ではありません (現在: ${csv:-不明})${RESET}" >&2
            echo -e "${YELLOW}先に Operator を更新してください: ./droneshop.sh up --only operators --sites DH${RESET}" >&2
            return 1 ;;
    esac
    # 2.1 は PostgreSQL 18。1.10 が作った 15 のデータは、そのままでは起動できない
    db_image=$(oc get statefulset backstage-psql-developer-hub -n "$RHDH_NAMESPACE" \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
    case "$db_image" in
        *postgresql-15*)
            echo -e "${RED}エラー: 1.10 が作った PostgreSQL 15 の DB が残っています${RESET}" >&2
            echo -e "${YELLOW}docs/rhdh-2.1-cutover.md の「2. PostgreSQL 15 → 18」を行ってから再実行してください${RESET}" >&2
            return 1 ;;
    esac
}

# secrets-rhdh.yaml の AI_AGENT_OIDC_CLIENT_SECRET は空なので、適用のたびに、直後にここで値を入れ直す。
# 空のままだと、kafka-topic-request プラグインが受け付けず、RHDH 全体が起動しない。
# 値は、aiagent.sh が Keycloak の rhdh-scaffolder に設定するものと同じ (lib/scaffolder-secret.sh)。
_apply_scaffolder_secret() {
    local v
    v="$(scaffolder_secret)" || return 1
    printf '{"stringData":{"AI_AGENT_OIDC_CLIENT_SECRET":"%s"}}' "$v" \
        | oc patch secret secrets-rhdh -n "$RHDH_NAMESPACE" --type=merge --patch-file /dev/stdin >/dev/null
}

deploy() {

    oc project "$RHDH_NAMESPACE"

    _check_rhdh21_prereq || exit 1

    # カスタムイメージの存在確認
    if ! oc get istag rhdh-hub-custom:2.1 -n "$RHDH_NAMESPACE" >/dev/null 2>&1; then
        echo -e "${RED}エラー: カスタムイメージ rhdh-hub-custom:2.1 が存在しません。${RESET}" >&2
        echo -e "${YELLOW}先に './script/developer-hub.sh customimage-21' を実行してビルドを完了させてください。${RESET}" >&2
        exit 1
    fi

    echo -e "${BLUE}デプロイの開始...${RESET}"

    # 自クラスタードメインを自動検出してsecrets-rhdh.yamlとapplication-request-template.yamlのデフォルトを更新
    local CLUSTER_API_URL
    CLUSTER_API_URL=$(oc whoami --show-server)
    local CLUSTER_DOMAIN
    CLUSTER_DOMAIN=$(echo "$CLUSTER_API_URL" | sed 's|https://api\.||' | sed 's|:6443||')
    local APPS_DOMAIN="apps.${CLUSTER_DOMAIN}"
    local RHDH_BASE_URL="https://backstage-developer-hub-${RHDH_NAMESPACE}.${APPS_DOMAIN}"

    echo -e "${BLUE}クラスタードメイン: ${APPS_DOMAIN}${RESET}"

    # secrets-rhdh.yaml の BASE_URL と AUTH_OIDC_METADATA_URL を現在のクラスタードメインで更新
    # (クォート付き/無し どちらの表記でも確実にマッチするよう、各項目とも2パターン用意する。
    #  以前 AUTH_OIDC_METADATA_URL がクォート無しで書かれていたためにこの置換がヒットせず、
    #  古いクラスタードメインのままSSO認証が失敗する事故があったための対策)
    sed -i.bak \
        -e "s|BASE_URL: \"https://backstage-developer-hub-${RHDH_NAMESPACE}\.apps\.[^\"]*\"|BASE_URL: \"${RHDH_BASE_URL}\"|" \
        -e "s|BASE_URL: https://backstage-developer-hub-${RHDH_NAMESPACE}\.apps\.[^[:space:]]*|BASE_URL: \"${RHDH_BASE_URL}\"|" \
        -e "s|AUTH_OIDC_METADATA_URL: \"https://sso\.apps\.[^\"]*\"|AUTH_OIDC_METADATA_URL: \"https://sso.${APPS_DOMAIN}/realms/rhdh/.well-known/openid-configuration\"|" \
        -e "s|AUTH_OIDC_METADATA_URL: https://sso\.apps\.[^[:space:]]*|AUTH_OIDC_METADATA_URL: \"https://sso.${APPS_DOMAIN}/realms/rhdh/.well-known/openid-configuration\"|" \
        -e "s|K8S_CLUSTER_NAME: \"[^\"]*\"|K8S_CLUSTER_NAME: \"${CLUSTER_DOMAIN}\"|" \
        -e "s|K8S_CLUSTER_NAME: [^\"[:space:]][^[:space:]]*|K8S_CLUSTER_NAME: \"${CLUSTER_DOMAIN}\"|" \
        -e "s|K8S_CLUSTER_URL: \"[^\"]*\"|K8S_CLUSTER_URL: \"${CLUSTER_API_URL}\"|" \
        -e "s|K8S_CLUSTER_URL: [^\"[:space:]][^[:space:]]*|K8S_CLUSTER_URL: \"${CLUSTER_API_URL}\"|" \
        -e "s|OPENMETADATA_URL: \"http://openmetadata-openmetadata\.apps\.[^\"]*\"|OPENMETADATA_URL: \"http://openmetadata-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|OPENMETADATA_URL: http://openmetadata-openmetadata\.apps\.[^[:space:]]*|OPENMETADATA_URL: \"http://openmetadata-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|OM_HTTPS_URL: \"https://om-proxy-openmetadata\.apps\.[^\"]*\"|OM_HTTPS_URL: \"https://om-proxy-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|OM_HTTPS_URL: https://om-proxy-openmetadata\.apps\.[^[:space:]]*|OM_HTTPS_URL: \"https://om-proxy-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|OM_PROXY_URL: \"https://om-proxy-openmetadata\.apps\.[^\"]*\"|OM_PROXY_URL: \"https://om-proxy-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|OM_PROXY_URL: https://om-proxy-openmetadata\.apps\.[^[:space:]]*|OM_PROXY_URL: \"https://om-proxy-openmetadata.${APPS_DOMAIN}\"|" \
        -e "s|AI_AGENT_BASE_URL: \"https://ai-agent-orchestrator-ai-agent-platform\.apps\.[^\"]*\"|AI_AGENT_BASE_URL: \"https://ai-agent-orchestrator-ai-agent-platform.${APPS_DOMAIN}\"|" \
        -e "s|AI_AGENT_BASE_URL: https://ai-agent-orchestrator-ai-agent-platform\.apps\.[^[:space:]]*|AI_AGENT_BASE_URL: \"https://ai-agent-orchestrator-ai-agent-platform.${APPS_DOMAIN}\"|" \
        -e "s|DATAMESH_CONSOLE_URL: \"[^\"]*\"|DATAMESH_CONSOLE_URL: \"https://datamesh-console-datamesh-console.${APPS_DOMAIN}\"|" \
        -e "s|DATAMESH_CONSOLE_HOST: \"[^\"]*\"|DATAMESH_CONSOLE_HOST: \"datamesh-console-datamesh-console.${APPS_DOMAIN}\"|" \
        "$REPO_ROOT/openshift/secrets-rhdh.yaml"
    rm -f "$REPO_ROOT/openshift/secrets-rhdh.yaml.bak"

    # 各クラスタのアプリドメイン (droneshop.sh が clusters.env から CLUSTER_DOMAIN_A/B/C を渡す)。
    # クラスタは新規ビルドのたびに変わるため、secrets-rhdh.yaml を毎回その値で更新する。
    local _cd_key _cd_val
    for _cd_key in CLUSTER_DOMAIN_A CLUSTER_DOMAIN_B CLUSTER_DOMAIN_C; do
        _cd_val="${!_cd_key:-}"
        [ -n "$_cd_val" ] || continue
        sed -i.bak -E "s|^(  ${_cd_key}:).*|\\1 \"${_cd_val}\"|" "$REPO_ROOT/openshift/secrets-rhdh.yaml"
        rm -f "$REPO_ROOT/openshift/secrets-rhdh.yaml.bak"
    done

    # A/B/C の Kubernetes API URL (K8S_CLUSTER_URL_* / TARGET_K8S_CLUSTER_URL_*) を clusters.env の最新クラスタで上書きする。
    # (droneshop.sh が SITE_DOMAIN_A/B/C=ocp.<id>.<sandbox>.opentlc.com を渡す)
    # トークンはクラスタごとに作り直しが必要なので system-token ステージで更新される。
    local _site _sd _sv
    for _site in A B C; do
        _sv="SITE_DOMAIN_${_site}"; _sd="${!_sv:-}"
        [ -n "$_sd" ] || continue
        sed -i.bak -E \
            -e "s|^(  K8S_CLUSTER_URL_${_site}:).*|\\1 \"https://api.${_sd}:6443\"|" \
            -e "s|^(  TARGET_K8S_CLUSTER_URL_${_site}:).*|\\1 \"https://api.${_sd}:6443\"|" \
            "$REPO_ROOT/openshift/secrets-rhdh.yaml"
        rm -f "$REPO_ROOT/openshift/secrets-rhdh.yaml.bak"
        echo -e "${BLUE}  ${_site}-cluster の API URL を https://api.${_sd}:6443 に更新しました${RESET}"
    done

    # 置換後、主要項目が実際に現在のクラスタードメインを指しているか検証する
    # (クォート有無以外の予期しない不一致でも、ここで気づけるようにする)
    local _mismatch=0
    for _key in BASE_URL AUTH_OIDC_METADATA_URL K8S_CLUSTER_NAME K8S_CLUSTER_URL OPENMETADATA_URL OM_HTTPS_URL OM_PROXY_URL AI_AGENT_BASE_URL DATAMESH_CONSOLE_URL; do
        if ! grep -q "^  ${_key}:.*${CLUSTER_DOMAIN}" "$REPO_ROOT/openshift/secrets-rhdh.yaml"; then
            echo -e "${RED}  ⚠ 警告: secrets-rhdh.yaml の ${_key} が現在のクラスタードメイン(${CLUSTER_DOMAIN})を指していません${RESET}" >&2
            _mismatch=1
        fi
    done
    [ "$_mismatch" -eq 0 ] && echo -e "${GREEN}  → secrets-rhdh.yaml のドメイン置換を確認しました${RESET}"

    # application-request-template.yaml の clusterDomain デフォルト値を更新
    local TEMPLATE_YAML="$REPO_ROOT/../developerhub-skeleton/application-request-template.yaml"
    if [ -f "$TEMPLATE_YAML" ]; then
        sed -i.bak \
            "s|default: apps\.ocp\.[^[:space:]]*\.opentlc\.com|default: ${APPS_DOMAIN}|" \
            "$TEMPLATE_YAML"
        rm -f "${TEMPLATE_YAML}.bak"
        echo -e "${BLUE}application-request-template.yaml の clusterDomain を ${APPS_DOMAIN} に更新しました${RESET}"
        (cd "$(dirname "$TEMPLATE_YAML")" && git add application-request-template.yaml && \
            git commit -m "Auto-update clusterDomain=${APPS_DOMAIN}" && \
            git push origin main) || true
    fi

    # 各アプリリポジトリの catalog-info.yaml には openmetadata/explore-url 等、
    # クラスタードメインを含むURLが直接ハードコードされている。
    # サンドボックス環境はクラスタが変わるたびにドメインも変わるため、
    # デプロイの度に古いドメインを現在のドメインへ自動置換してpushする。
    local _app_repo _catalog_info _old_domain_pattern
    _old_domain_pattern='ocp\.[a-z0-9]+\.sandbox[0-9]+\.opentlc\.com'
    for _app_repo in quarkusdroneshop-web quarkusdroneshop-counter quarkusdroneshop-homeoffice \
        quarkusdroneshop-homeoffice-ui quarkusdroneshop-homecustomer-ui quarkusdroneshop-inventory quarkusdroneshop-qdca10 \
        quarkusdroneshop-qdca10pro quarkusdroneshop-reward; do
        _catalog_info="$REPO_ROOT/../${_app_repo}/catalog-info.yaml"
        [ -f "$_catalog_info" ] || continue

        if grep -qE "$_old_domain_pattern" "$_catalog_info" && ! grep -q "${CLUSTER_DOMAIN}" "$_catalog_info"; then
            sed -i.bak -E "s|${_old_domain_pattern}|${CLUSTER_DOMAIN}|g" "$_catalog_info"
            rm -f "${_catalog_info}.bak"
            echo -e "${BLUE}${_app_repo}/catalog-info.yaml のドメインを ${CLUSTER_DOMAIN} に更新しました${RESET}"
            (cd "$(dirname "$_catalog_info")" && git add catalog-info.yaml && \
                git commit -m "Auto-update OpenMetadata explore-url domain to ${CLUSTER_DOMAIN}" && \
                git push origin main) || true
        fi
    done

    # app-config-rhdh / secrets-rhdh は Backstage CR の apply より先に用意する。
    # RHDH Operator は reconcile の前処理 (preprocess backstage spec) で
    # app-config-rhdh ConfigMap を読み込むため、これが存在しないと
    # reconcile自体が "ConfigMap app-config-rhdh not found" で失敗し続け、
    # Deployment/PostgresCluster/Secret が一切作成されない。以前はこの
    # apply を Deployment/Secret 作成待機ループの後に置いていたが、
    # 「ConfigMapが無いとDeploymentができない」→「Deploymentができるまで
    # ConfigMapを適用しない」という循環待ちになり、新規クラスターでの
    # 初回デプロイが必ず10分タイムアウトで失敗していた
    # (2026-07-24, 新規クラスタ sandbox242 で発生・原因調査済み)。
    oc apply -f "$REPO_ROOT/openshift/app-config-rhdh-2.1.yaml" -n "$RHDH_NAMESPACE"
    oc apply -f "$REPO_ROOT/openshift/secrets-rhdh.yaml" -n "$RHDH_NAMESPACE"
    _apply_scaffolder_secret || exit 1
    # dynamic-plugins-rhdh も preprocess backstage spec で読み込まれるため、CR の apply より先に用意する。
    # 2.1 の ConfigMap は、独自プラグインの .tgz の integrity を持つ。.tgz はイメージの中身から作るので、
    # ビルドのたびに変わりうる。先に plugin-proxy-server を立てて、配信される実ファイルから計算し直し、
    # その値を入れた一時コピーを適用する (リポジトリの yaml は書き換えない)。
    # plugin-server.yaml には、RHDH Pod から plugin-proxy-server への NetworkPolicy も含まれる。
    echo -e "${BLUE}プラグインサーバー (plugin-proxy-server) を適用中...${RESET}"
    oc apply -f "$REPO_ROOT/openshift/plugin-server.yaml" -n "$RHDH_NAMESPACE"
    oc rollout restart deployment/plugin-proxy-server -n "$RHDH_NAMESPACE"
    oc rollout status deployment/plugin-proxy-server -n "$RHDH_NAMESPACE" --timeout=300s \
        || { echo -e "${RED}エラー: plugin-proxy-server が起動しません${RESET}" >&2; exit 1; }
    local _plugins_tmp
    _plugins_tmp="$(mktemp)"
    cp "$REPO_ROOT/openshift/dynamic-plugins-rhdh-2.1.yaml" "$_plugins_tmp"
    _update_integrity_21 "$_plugins_tmp" strict $PLUGINS_21 || { rm -f "$_plugins_tmp"; exit 1; }
    oc apply -f "$_plugins_tmp" -n "$RHDH_NAMESPACE"
    rm -f "$_plugins_tmp"

    # GITHUB_TOKEN は secrets-rhdh.yaml に意図的に含まれない (apply のたびに固定値へ
    # 巻き戻るのを防ぐため)。未設定のままだと scaffolder の GitHub 連携
    # (リポジトリ作成/push) が "No token available for host: github.com" で
    # 必ず失敗するため、deploy 実行時に毎回設定済みか確認し、無ければここで設定する。
    _ensure_github_token

    local hold=0
    if oc get backstage developer-hub -n "$RHDH_NAMESPACE" &>/dev/null; then
        oc replace -f "$REPO_ROOT/openshift/developer-hub.yaml" -n "$RHDH_NAMESPACE"
    else
        hold=1
        _apply_backstage_held
    fi

    # Backstage CR (developer-hub.yaml) の apply は非同期。RHDH Operator が
    # これを reconcile して実際の Deployment / PostgresCluster / Secret
    # (backstage-psql-secret-developer-hub) を作成するまでには数十秒〜数分
    # かかる。ここで待たずに進むと、直後の _check_db_password_match は
    # Secret 未作成のため無条件でスキップし、oc rollout status は
    # Deployment 自体が無いため "NotFound" で即エラー終了してしまう
    # (2026-07-23, 新規クラスタで発生・原因調査済み)。
    echo -e "${BLUE}RHDH Operator による Backstage CR の reconcile (Deployment/DBシークレット作成) を待機中...${RESET}"
    local _wait_elapsed=0
    local _wait_timeout=600
    until oc get deployment backstage-developer-hub -n "$RHDH_NAMESPACE" &>/dev/null \
        && oc get secret backstage-psql-secret-developer-hub -n "$RHDH_NAMESPACE" &>/dev/null; do
        if [ "$_wait_elapsed" -ge "$_wait_timeout" ]; then
            echo -e "${RED}エラー: ${_wait_timeout}秒待っても Deployment/DBシークレットが作成されませんでした。${RESET}" >&2
            echo -e "${RED}RHDH Operator (rhdh-operator namespace) の状態を確認してください: oc get pods -n rhdh-operator${RESET}" >&2
            exit 1
        fi
        sleep 10
        _wait_elapsed=$((_wait_elapsed + 10))
    done
    echo -e "${GREEN}  → Deployment/DBシークレットの作成を確認しました (${_wait_elapsed}秒待機)${RESET}"

    # {{ ocp_apps_domain }} を実際のドメインに置換してから apply
    echo -e "${BLUE}OpenMetadata URLのドメインを ${APPS_DOMAIN} に置換して適用...${RESET}"
    sed "s|{{ ocp_apps_domain }}|${APPS_DOMAIN}|g" \
        "$REPO_ROOT/openshift/catalog-info.yaml" | oc apply -f - -n "$RHDH_NAMESPACE"
    sed "s|{{ ocp_apps_domain }}|${APPS_DOMAIN}|g" \
        "$REPO_ROOT/openshift/om-proxy.yaml" | oc apply -f -

    oc apply -f "$REPO_ROOT/openshift/k8-plugin-sa.yaml" -n "$RHDH_NAMESPACE"

    oc adm policy add-cluster-role-to-user edit \
        -z rhdh-k8s-plugin \
        -n "$RHDH_NAMESPACE"

    oc adm policy add-cluster-role-to-user view \
        -z rhdh-k8s-plugin \
        -n "$RHDH_NAMESPACE"

    # DBパスワードの整合性確認（不一致の場合は警告のみ、デプロイは継続する）
    _check_db_password_match

    if [ "$hold" = 1 ]; then
        # 起動の前に、バックアップの復元と A/B/C のトークンの設定を済ませる
        if [ "${RESTORE_DATA:-y}" != "n" ]; then
            RHDH_HOLD=1 _auto_restore_data || echo -e "${YELLOW}警告: データ復元に失敗しました。後で '$0 restore' を再実行できます。${RESET}"
        fi
        if [ -n "${SITE_KUBECONFIG_A:-}${SITE_KUBECONFIG_B:-}${SITE_KUBECONFIG_C:-}" ]; then
            RHDH_HOLD=1 system_token
        fi
        echo -e "${BLUE}準備ができたので、Developer Hub を起動します...${RESET}"
        _start_backstage
    fi

    # ロールアウト完了を待機（imagePullPolicy: Always は developer-hub.yaml で設定済み）
    echo -e "${BLUE}Deploymentのロールアウトを待機中...${RESET}"
    _wait_rhdh_rollout
    [ "$hold" != 1 ] || _mark_booted

    # デプロイ後にルートを取得して表示
    ROUTE_HOST=$(oc get route backstage-developer-hub \
        -n "$RHDH_NAMESPACE" \
        -o jsonpath='{.spec.host}' 2>/dev/null || echo "")
    if [ -n "$ROUTE_HOST" ]; then
        echo -e "${GREEN}Developer Hub URL: https://${ROUTE_HOST}${RESET}"
    fi

    # バックアップ (backup-dh-export/rhdh) を復元する (RESTORE_DATA=n でスキップ)
    if [ "$hold" != 1 ] && [ "${RESTORE_DATA:-y}" != "n" ]; then
        _auto_restore_data || echo -e "${YELLOW}警告: データ復元に失敗しました。deploy 自体は完了しています。後で '$0 restore' を再実行できます。${RESET}"
    fi

    echo -e "${GREEN}デプロイ完了${RESET}"
}

# -----------------------------------------------------------------------------
# Developer Hub の DB のバックアップ (pg_dumpall。script/backup-for-rebuild.sh が作る) を復元する。
#   DEVELOPERHUB_EXPORT_DIR : ダンプのあるディレクトリ (既定: <repo>/../backup-dh-export/rhdh)
#   DEVELOPERHUB_DUMP       : 復元するダンプを明示 (既定: ディレクトリ内の postgres-all.sql.gz / backstage_psql_dump_*.sql[.gz] の最新)
# 注意: pg_dumpall には ROLE 定義 (パスワードハッシュ含む) が入っており、そのまま流すと
# 新クラスタの DB パスワード (backstage-psql-secret-developer-hub) が旧値に上書きされて
# Backstage が接続できなくなる。そのため CREATE/ALTER ROLE 行は除外して復元する。
_find_rhdh_dump() {
    local dir="${DEVELOPERHUB_EXPORT_DIR:-$(latest_backup_dir "$REPO_ROOT/../backup-dh-export")/rhdh}"
    if [ -n "${DEVELOPERHUB_DUMP:-}" ]; then echo "$DEVELOPERHUB_DUMP"; return 0; fi
    ls -1t "$dir"/postgres-all.sql.gz "$dir"/backstage_psql_dump_*.sql "$dir"/backstage_psql_dump_*.sql.gz 2>/dev/null | head -1
}

# deploy から呼ぶ。再実行のたびに DB がバックアップの内容に戻らないよう、復元済みなら何もしない
# (やり直すときは ./script/developer-hub.sh restore)
_auto_restore_data() {
    # 印は DB の PVC に付ける。PVC を作り直せば印も消え、もう一度復元される
    if [ -n "$(oc get pvc data-backstage-psql-developer-hub-0 -n "$RHDH_NAMESPACE" \
            -o jsonpath='{.metadata.annotations.rhdh-data-restored}' 2>/dev/null || true)" ]; then
        echo -e "${YELLOW}Developer Hub のデータは復元済みです。自動では復元しません (やり直す: $0 restore)${RESET}"
        return 0
    fi
    restore_data
}

restore_data() {
    local dir dump pod filtered db dbs
    dir="${DEVELOPERHUB_EXPORT_DIR:-$(latest_backup_dir "$REPO_ROOT/../backup-dh-export")/rhdh}"
    dump="$(_find_rhdh_dump)"
    if [ -z "$dump" ] || [ ! -f "$dump" ]; then
        echo -e "${YELLOW}復元するダンプが見つかりません (${dir})。スキップします。${RESET}"
        return 0
    fi
    pod="backstage-psql-developer-hub-0"
    echo -e "${BLUE}Developer Hub データ復元: $(basename "$dump") ($(du -h "$dump" | cut -f1))${RESET}"
    # 作りたてのときは起動より前に呼ばれるので、DB の Pod ができるまで待つ
    local i
    for i in $(seq 1 60); do
        oc get pod "$pod" -n "$RHDH_NAMESPACE" &>/dev/null && break
        sleep 10
    done
    oc wait --for=condition=Ready "pod/$pod" -n "$RHDH_NAMESPACE" --timeout=600s || return 1

    filtered="$(mktemp -t rhdh_restore.XXXXXX)"
    # gzip -dcf は、圧縮されていないファイルもそのまま通す
    gzip -dcf "$dump" | grep -Ev '^(CREATE|ALTER|DROP) ROLE ' > "$filtered" \
        || { echo -e "${RED}エラー: ダンプを読めません: $dump${RESET}" >&2; rm -f "$filtered"; return 1; }

    # Backstage を止めて既存のプラグイン DB を削除し、ダンプの内容で作り直す
    oc scale deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --replicas=0
    oc wait --for=delete pod -l rhdh.redhat.com/app=backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout=120s 2>/dev/null || true
    dbs="$(grep -E '^CREATE DATABASE "?backstage_plugin_' "$filtered" | awk '{print $3}' | tr -d '"')"
    for db in $dbs; do
        oc exec -n "$RHDH_NAMESPACE" "$pod" -- bash -c \
            "PGPASSWORD=\"\$POSTGRES_PASSWORD\" psql -U \"\$PGUSER\" -h 127.0.0.1 -d postgres -qc 'DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)'" >/dev/null
    done

    oc cp "$filtered" "$RHDH_NAMESPACE/$pod:/tmp/rhdh_restore.sql"
    oc exec -n "$RHDH_NAMESPACE" "$pod" -- bash -c \
        'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$PGUSER" -h 127.0.0.1 -d postgres -q -f /tmp/rhdh_restore.sql >/tmp/rhdh_restore.log 2>&1; tail -3 /tmp/rhdh_restore.log; rm -f /tmp/rhdh_restore.sql'
    rm -f "$filtered"

    # 起動を待たせているときは、起動は呼び出し元で 1 回だけ行う
    if [ "${RHDH_HOLD:-0}" != 1 ]; then
        oc scale deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --replicas=1
        oc rollout status deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout=900s
    fi
    oc annotate pvc data-backstage-psql-developer-hub-0 -n "$RHDH_NAMESPACE" --overwrite \
        "rhdh-data-restored=$(basename "$dump")" >/dev/null || true
    echo -e "${GREEN}Developer Hub データ復元が完了しました ($(basename "$dump"))${RESET}"
}

_setup_pull_secret() {
    # registry.redhat.io の有効な認証情報を持つ設定ファイルを探す。
    # podmanは既定で ~/.config/containers/auth.json、dockerは ~/.docker/config.json を
    # 使い分けており、`podman login`していても~/.docker/config.jsonにはauthが空のまま
    # 残ることがある。気づかずそちらをSecretへコピーするとイメージインポート時の
    # "unauthorized" で初めて発覚するため、事前に両方probeして案内する
    # REGISTRY_AUTH_FILE は、runner.sh がコンテナに渡す、ホストの認証ファイル (podman と同じ環境変数)
    local candidates=(
        ${REGISTRY_AUTH_FILE:+"$REGISTRY_AUTH_FILE"}
        "$HOME/.config/containers/auth.json"
        "$HOME/.docker/config.json"
    )
    local auth_file=""
    for f in "${candidates[@]}"; do
        if [ -f "$f" ] && python3 -c "
import json, sys
with open('$f') as fh:
    d = json.load(fh)
auth = d.get('auths', {}).get('registry.redhat.io', {})
sys.exit(0 if auth.get('auth') else 1)
" 2>/dev/null; then
            auth_file="$f"
            break
        fi
    done

    if [ -z "$auth_file" ]; then
        echo -e "${RED}registry.redhat.io の有効な認証情報が見つかりません。${RESET}" >&2
        echo -e "${YELLOW}Customer Portal アカウントでログインしてから再実行してください:${RESET}" >&2
        echo "       docker login registry.redhat.io" >&2
        echo "       (または: podman login registry.redhat.io)" >&2
        exit 1
    fi

    echo "  registry.redhat.io の認証情報を使用: ${auth_file}"

    # Scopioの認証情報をセットする
    oc create secret generic redhat-pull-secret \
        --from-file=.dockerconfigjson="$auth_file" \
        --type=kubernetes.io/dockerconfigjson \
        -n "$RHDH_NAMESPACE" \
        --dry-run=client -o yaml | oc apply -f -

    # Podに認証情報をリンクする
    oc secrets link default redhat-pull-secret --for=pull
    oc secrets link builder redhat-pull-secret --for=pull
}

_setup_build() {
    _setup_pull_secret

    # RHDHのイメージを取得する
    if ! oc get istag rhdh-hub-rhel9:1.10.1 >/dev/null 2>&1; then
        oc import-image rhdh-hub-rhel9:1.10.1 \
            --from=registry.redhat.io/rhdh/rhdh-hub-rhel9:1.10.1 \
            --confirm
    else
        echo "ImageStreamTag rhdh-hub-rhel9:1.10.1 already exists. Skipping import."
    fi

    # BuildConfigが存在しない場合のみ新規作成（キャッシュ保持のため削除しない）
    if ! oc get buildconfig rhdh-hub-custom -n "$RHDH_NAMESPACE" >/dev/null 2>&1; then
        echo -e "${BLUE}BuildConfig を新規作成します...${RESET}"
        oc new-build \
            --name=rhdh-hub-custom \
            -n "$RHDH_NAMESPACE" \
            --binary \
            --strategy=docker \
            --to=rhdh-hub-custom:latest

        oc patch bc rhdh-hub-custom \
            -n "$RHDH_NAMESPACE" \
            --type=merge \
            -p '{
                "spec": {
                    "strategy": {
                        "dockerStrategy": {
                            "dockerfilePath": "dockerfile-rhdh"
                        }
                    },
                    "resources": {
                        "requests": {
                            "cpu": "2",
                            "memory": "6Gi",
                            "ephemeral-storage": "20Gi"
                        },
                        "limits": {
                            "cpu": "4",
                            "memory": "12Gi",
                            "ephemeral-storage": "60Gi"
                        }
                    }
                }
            }'
    else
        echo -e "${BLUE}BuildConfig は既存のものを再利用します（Dockerレイヤーキャッシュ保持）${RESET}"
    fi
}

_local_build() {
    local build_dir="$1"

    echo -e "${BLUE}ローカルビルド開始: $build_dir${RESET}"

    # node / yarn の存在確認
    if ! command -v node &>/dev/null; then
        echo -e "${RED}エラー: node が見つかりません。Node.js をインストールしてください。${RESET}" >&2
        exit 1
    fi
    if ! command -v yarn &>/dev/null; then
        echo -e "${RED}エラー: yarn が見つかりません。corepack enable を実行してください。${RESET}" >&2
        exit 1
    fi

    echo -e "${BLUE}node: $(node --version) / yarn: $(yarn --version)${RESET}"

    # 依存インストール（yarn.lock が変わっていなければ高速）
    (cd "$build_dir" && yarn install --immutable) || {
        echo -e "${RED}yarn install に失敗しました。${RESET}" >&2
        exit 1
    }

    # ビルド実行
    (cd "$build_dir" && yarn build) || {
        echo -e "${RED}yarn build に失敗しました。${RESET}" >&2
        exit 1
    }

    echo -e "${GREEN}ローカルビルド完了${RESET}"
}

_stage_tarballs() {
    local build_dir="$1"
    local skeleton="$build_dir/packages/backend/dist/skeleton.tar.gz"
    local bundle="$build_dir/packages/backend/dist/bundle.tar.gz"

    if [ ! -f "$skeleton" ] || [ ! -f "$bundle" ]; then
        echo -e "${RED}エラー: tarball が見つかりません。ローカルビルドを実行します...${RESET}"
        _local_build "$build_dir"
    fi

    # .dockerignore が **/dist を除外するため、ルートへコピーして回避
    cp "$skeleton" "$build_dir/skeleton.tar.gz"
    cp "$bundle"   "$build_dir/bundle.tar.gz"
    echo -e "${GREEN}tarball をビルドコンテキストのルートに配置しました${RESET}"
    echo -e "${GREEN}  skeleton: $(du -sh "$build_dir/skeleton.tar.gz" | cut -f1)${RESET}"
    echo -e "${GREEN}  bundle  : $(du -sh "$build_dir/bundle.tar.gz"   | cut -f1)${RESET}"
}

_cleanup_tarballs() {
    local build_dir="$1"
    rm -f "$build_dir/skeleton.tar.gz" "$build_dir/bundle.tar.gz"
}

# -----------------------------------------------------------------------------
# RHDH 2.1 用の共通処理
# -----------------------------------------------------------------------------
# plugin-proxy-server が配信する独自プラグイン (openshift/plugin-server.yaml の pack-plugins と同じ並び)
PLUGINS_21="test-report data-catalog menu-links kafka-topic-request-scaffolder-actions coding-spec-field"

# Node 24 で、2.1 用のバックエンドと、各プラグインの dist-dynamic をローカルビルドする
#   _local_build_21 <developerhub ディレクトリ> <plugin>...
_local_build_21() {
    local dh_dir="$1"; shift
    (
        export NVM_DIR="$HOME/.nvm"
        # shellcheck disable=SC1091
        [ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"
        nvm use 24 >/dev/null 2>&1 || { echo -e "${RED}エラー: Node 24 がありません (nvm install 24)${RESET}" >&2; exit 1; }
        echo "node: $(node --version) / yarn: $(cd "$dh_dir" && yarn --version)"
        cd "$dh_dir" || exit 1
        yarn install --immutable || exit 1
        # coding-spec-field は、yarn build (backstage-cli package build) の前に、型定義 (dist-types) が要る。
        # turbo の tsc は、プラグイン内に出力するため、ここで、build が読む場所 (dist-types/plugins/...) に出す。
        rm -rf dist-types/plugins/coding-spec-field
        npx tsc -p plugins/coding-spec-field/tsconfig.json --declaration --emitDeclarationOnly --noEmit false \
            --outDir dist-types/plugins/coding-spec-field --skipLibCheck || exit 1
        yarn build || exit 1
        for p in "$@"; do
            echo "--- plugin export: $p"
            (cd "$dh_dir/plugins/$p" && yarn dlx @red-hat-developer-hub/cli plugin export) || exit 1
        done
    )
}

# 配信される .tgz から integrity を計算して、yaml に書き込む
#   _update_integrity_21 <yaml> <strict|skip-missing> <plugin>...
_update_integrity_21() {
    local plugins_yaml="$1" mode="$2"; shift 2
    local server_pod
    server_pod=$(oc get pod -n "$RHDH_NAMESPACE" -l app=plugin-proxy-server \
        --no-headers 2>/dev/null | grep "1/1.*Running" | grep -v Terminating | awk '{print $1}' | head -1)
    [ -n "$server_pod" ] || { echo -e "${RED}エラー: plugin-proxy-server の Pod が見つかりません${RESET}" >&2; return 1; }

    local pairs=() p hex
    for p in "$@"; do
        hex=$(oc exec -n "$RHDH_NAMESPACE" -c httpd "$server_pod" -- sh -c \
            "sha512sum /tarball/internal-plugin-${p}-dynamic-0.1.0.tgz 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)
        if [ -n "$hex" ]; then
            echo -e "${GREEN}  → ${p}: OK${RESET}"
            pairs+=("${p}=${hex}")
        elif [ "$mode" = strict ]; then
            echo -e "${RED}エラー: ${p} の tgz が配信されていません (イメージ rhdh-hub-custom:2.1 に含まれているか確認)${RESET}" >&2
            return 1
        else
            echo -e "${YELLOW}  → ${p}: tgz が配信されていないためスキップ (yaml は変更しない)${RESET}"
        fi
    done
    [ ${#pairs[@]} -gt 0 ] || { echo -e "${RED}エラー: 計算できた tgz がありません${RESET}" >&2; return 1; }

    python3 - "$plugins_yaml" "${pairs[@]}" <<'PYEOF'
import base64, re, sys

yaml_file, pairs = sys.argv[1], sys.argv[2:]
content = open(yaml_file, encoding="utf-8").read()
for pair in pairs:
    name, hexdigest = pair.split("=", 1)
    value = "sha512-" + base64.b64encode(bytes.fromhex(hexdigest)).decode()
    assert len(value) == 95, (name, len(value))
    pat = re.compile(r"(internal-plugin-" + re.escape(name) + r"-dynamic[^\n]*\n(?:[^\n]*\n){0,3}?\s*integrity:)\s*'[^']*'")
    content, n = pat.subn(lambda m: m.group(1) + f" '{value}'", content)
    if n != 1:
        sys.exit(f"{name}: integrity の行が見つからない/複数 ({n})")
    print(f"  {name}: {value[:24]}...")
open(yaml_file, "w", encoding="utf-8").write(content)
PYEOF
}

# バイナリビルドで送るディレクトリを作り、そのパスを出力する。
# oc start-build --from-dir は .dockerignore を読まず、node_modules なども全部送る (数 GB)。
# 送信の途中で切れて失敗するため、Dockerfile と、Dockerfile が COPY するものだけを集める。
#   _make_build_context <developerhub ディレクトリ> <Dockerfile 名>
_make_build_context() {
    local src="$1" dockerfile="$2" ctx path
    ctx=$(mktemp -d "${TMPDIR:-/tmp}/rhdh-build.XXXXXX") || return 1
    cp "$src/$dockerfile" "$ctx/$dockerfile" || { rm -rf "$ctx"; return 1; }
    # COPY の最後の引数はコピー先。--from などのオプション付きは、ビルドコンテキストを使わない
    while IFS= read -r path; do
        mkdir -p "$ctx/$(dirname "$path")" && cp -R "$src/$path" "$ctx/$path" || {
            echo -e "${RED}エラー: $dockerfile が使う $path がありません${RESET}" >&2
            rm -rf "$ctx"; return 1
        }
    done < <(awk '$1 == "COPY" && $2 !~ /^--/ { for (i = 2; i < NF; i++) print $i }' "$src/$dockerfile")
    echo "$ctx"
}

customimage() {

    oc project "$RHDH_NAMESPACE"

    local build_dir
    build_dir="$(cd "$REPO_ROOT/../developerhub-skeleton/developerhub" && pwd)"

    _stage_tarballs "$build_dir"
    _setup_build

    # 完了済みPodの削除（ディスク確保）
    oc delete pod -A --field-selector=status.phase=Succeeded --ignore-not-found

    echo -e "${BLUE}ビルドディレクトリ: $build_dir${RESET}"
    local ctx
    ctx=$(_make_build_context "$build_dir" dockerfile-rhdh) || return 1
    echo -e "${BLUE}送る内容: $(du -sh "$ctx" | cut -f1)${RESET}"
    oc start-build rhdh-hub-custom -n "$RHDH_NAMESPACE" --from-dir="$ctx" --follow
    local rc=$?
    rm -rf "$ctx"
    _cleanup_tarballs "$build_dir"
    [ $rc -eq 0 ] || return $rc

    echo -e "${GREEN}カスタムイメージのビルド完了${RESET}"
}

# RHDH 2.1 (Backstage 1.54.9 / RHEL 10) 用の別 BuildConfig。
# 1.10 用の rhdh-hub-custom BuildConfig / rhdh-hub-custom:latest には触れない。
_setup_build_21() {
    _setup_pull_secret

    if ! oc get istag rhdh-hub-rhel10:2.1 >/dev/null 2>&1; then
        oc import-image rhdh-hub-rhel10:2.1 \
            --from=registry.redhat.io/rhdh/rhdh-hub-rhel10:2.1 \
            --confirm
    else
        echo "ImageStreamTag rhdh-hub-rhel10:2.1 already exists. Skipping import."
    fi

    if ! oc get buildconfig rhdh-hub-custom-21 -n "$RHDH_NAMESPACE" >/dev/null 2>&1; then
        echo -e "${BLUE}BuildConfig rhdh-hub-custom-21 を新規作成します...${RESET}"
        oc new-build \
            --name=rhdh-hub-custom-21 \
            -n "$RHDH_NAMESPACE" \
            --binary \
            --strategy=docker \
            --to=rhdh-hub-custom:2.1

        oc patch bc rhdh-hub-custom-21 \
            -n "$RHDH_NAMESPACE" \
            --type=merge \
            -p '{
                "spec": {
                    "strategy": {
                        "dockerStrategy": {
                            "dockerfilePath": "dockerfile-rhdh-2.1",
                            "from": {
                                "kind": "ImageStreamTag",
                                "name": "rhdh-hub-rhel10:2.1"
                            }
                        }
                    },
                    "resources": {
                        "requests": {
                            "cpu": "1",
                            "memory": "2Gi",
                            "ephemeral-storage": "10Gi"
                        },
                        "limits": {
                            "cpu": "2",
                            "memory": "6Gi",
                            "ephemeral-storage": "30Gi"
                        }
                    }
                }
            }'
    else
        echo -e "${BLUE}BuildConfig rhdh-hub-custom-21 は既存のものを再利用します${RESET}"
    fi
}

# RHDH 2.1 ベースのイメージを rhdh-hub-custom:2.1 としてビルドする。
# 稼働中の Developer Hub (Deployment/Backstage CR/Subscription) は変更しない。
customimage_21() {

    oc project "$RHDH_NAMESPACE"

    local build_dir
    build_dir="$(cd "$REPO_ROOT/../developerhub-skeleton/developerhub" && pwd)"

    # tarball / dist-dynamic は 2.1 用にローカルビルド済みであること
    # (Node 24 + yarn 4.17: yarn install && yarn build、各プラグインで
    #  yarn dlx @red-hat-developer-hub/cli plugin export)。無いものがあれば、ここで作る
    local _p _missing=0
    [ -f "$build_dir/packages/backend/dist/skeleton.tar.gz" ] && [ -f "$build_dir/packages/backend/dist/bundle.tar.gz" ] || _missing=1
    for _p in $PLUGINS_21; do
        [ -d "$build_dir/plugins/$_p/dist-dynamic" ] || _missing=1
    done
    if [ "$_missing" = 1 ]; then
        echo -e "${BLUE}2.1 用の成果物が無いため、ローカルビルドします (Node 24)...${RESET}"
        _local_build_21 "$build_dir" $PLUGINS_21 || { echo -e "${RED}ローカルビルドに失敗しました${RESET}" >&2; return 1; }
    fi
    _stage_tarballs "$build_dir"
    _setup_build_21

    # 完了済みPodの削除（ディスク確保）
    oc delete pod -A --field-selector=status.phase=Succeeded --ignore-not-found

    echo -e "${BLUE}ビルドディレクトリ: $build_dir${RESET}"
    local ctx
    ctx=$(_make_build_context "$build_dir" dockerfile-rhdh-2.1) || return 1
    echo -e "${BLUE}送る内容: $(du -sh "$ctx" | cut -f1)${RESET}"
    oc start-build rhdh-hub-custom-21 -n "$RHDH_NAMESPACE" --from-dir="$ctx" --follow
    local rc=$?
    rm -rf "$ctx"
    _cleanup_tarballs "$build_dir"

    if [ $rc -ne 0 ]; then
        echo -e "${RED}RHDH 2.1 カスタムイメージのビルドに失敗しました${RESET}" >&2
        return $rc
    fi
    echo -e "${GREEN}RHDH 2.1 カスタムイメージ(rhdh-hub-custom:2.1)のビルド完了${RESET}"
}

resetcustombuild() {

    oc project "$RHDH_NAMESPACE"

    local build_dir
    build_dir="$(cd "$REPO_ROOT/../developerhub-skeleton/developerhub" && pwd)"

    # resetcustombuild は常にフレッシュなビルドを保証する
    _local_build "$build_dir"
    _stage_tarballs "$build_dir"

    echo -e "${YELLOW}BuildConfigとImageStreamを削除してキャッシュをリセットします...${RESET}"
    oc delete -f "$REPO_ROOT/openshift/developer-hub.yaml" --ignore-not-found
    oc delete buildconfig rhdh-hub-custom --ignore-not-found
    oc delete imagestream rhdh-hub-custom --ignore-not-found
    oc delete builds --all --ignore-not-found

    _setup_build

    # 完了済みPodの削除（ディスク確保）
    oc delete pod -A --field-selector=status.phase=Succeeded --ignore-not-found

    echo -e "${BLUE}ビルドディレクトリ: $build_dir${RESET}"
    local ctx
    ctx=$(_make_build_context "$build_dir" dockerfile-rhdh) || return 1
    echo -e "${BLUE}送る内容: $(du -sh "$ctx" | cut -f1)${RESET}"
    oc start-build rhdh-hub-custom -n "$RHDH_NAMESPACE" --from-dir="$ctx" --follow
    local rc=$?
    rm -rf "$ctx"
    _cleanup_tarballs "$build_dir"
    [ $rc -eq 0 ] || return $rc

    echo -e "${GREEN}リセットビルド完了${RESET}"
}

# rhbk-operator (Red Hat build of Keycloak) 本体・DB(PostgresCluster)・Keycloak CR
# が未導入の場合にインストールする。realm/client/user のセットアップ(REST API経由)
# は既に Keycloak が動いている前提だったため、初回セットアップ時にここで前段の
# インフラ導入まで面倒を見る。既に導入済みなら各ステップは idempotent にスキップされる。
_ensure_keycloak_operator() {
    echo -e "${BLUE}=== Keycloak Operator / DB / CR セットアップ確認 ===${RESET}"

    if ! oc get ns keycloak &>/dev/null; then
        oc new-project keycloak
    fi

    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    if ! oc get crd keycloaks.k8s.keycloak.org &>/dev/null; then
        echo -e "${RED}ERROR: Keycloak (RHBK) Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}" >&2
        exit 1
    fi
    echo -e "${GREEN}  → rhbk-operator を確認しました ✓${RESET}"

    # PostgresCluster CRD はこのクラスタに Crunchy Postgres Operator が
    # 未導入だと存在しない(droneshopdb は別サイト(A/B/C)由来の環境では
    # あらかじめ入っている前提だったが、このRHOAI/DHクラスタには無い)
    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    if ! oc get crd postgresclusters.postgres-operator.crunchydata.com &>/dev/null; then
        echo -e "${RED}ERROR: Crunchy Postgres Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}" >&2
        exit 1
    fi

    # Keycloak の DB: 素の PostgreSQL (Deployment keycloak-pgsql)。A/B/C/DH の実際の構成と同じ。
    # (Crunchy の PostgresCluster は、SCC (fsGroup) の問題が出やすいため、Keycloak では使わない。openshift/keycloak-db.yaml は旧案)
    echo -e "${BLUE}[DB] keycloak-pgsql 確認中...${RESET}"
    if ! oc get secret keycloak-pgsql-user -n keycloak &>/dev/null; then
        # 無いときだけ、乱数で作る (既にあるものは、上書きしない)。値は、一時ファイル経由で渡し、表示しない
        local _kd; _kd="$(mktemp -d)"
        printf '%s' "keycloak" > "$_kd/user"; printf '%s' "keycloak" > "$_kd/dbname"
        printf '%s' "keycloak-pgsql.keycloak.svc" > "$_kd/host"; printf '%s' "5432" > "$_kd/port"
        openssl rand -hex 8 | tr -d '\n' > "$_kd/password"
        oc create secret generic keycloak-pgsql-user -n keycloak \
            --from-file=user="$_kd/user" --from-file=password="$_kd/password" --from-file=dbname="$_kd/dbname" \
            --from-file=host="$_kd/host" --from-file=port="$_kd/port" >/dev/null
        rm -rf "$_kd"
        echo -e "${GREEN}  → Secret keycloak-pgsql-user を作成しました (乱数)${RESET}"
    fi
    oc apply -f "$REPO_ROOT/openshift/keycloak-pgsql.yaml"
    oc rollout status deploy/keycloak-pgsql -n keycloak --timeout=300s
    echo -e "${GREEN}  → keycloak-pgsql 準備完了${RESET}"

    # PostgreSQL 15+ ではデフォルトで public スキーマの CREATE 権限が
    # DB owner(postgres)にしか無く、Crunchy の users[].databases はDB owner化までは
    # しないため、keycloak ユーザーで Liquibase migration すると
    # "permission denied for schema public" で起動失敗する。idempotent なので毎回流す
    local pg_pod
    pg_pod=$(oc get pods -n keycloak -l postgres-operator.crunchydata.com/role=master -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    if [ -n "$pg_pod" ]; then
        oc exec -n keycloak "$pg_pod" -c database -- psql -U postgres -d keycloak -c "GRANT ALL ON SCHEMA public TO keycloak;" &>/dev/null || true
    fi

    echo -e "${BLUE}[CR] Keycloak CR 確認中...${RESET}"
    DOMAIN_NAME="$DOMAIN_NAME" envsubst < "$REPO_ROOT/openshift/keycloak-cr.yaml" | oc apply -f-

    echo -e "${BLUE}[CR] Keycloak Ready を待っています(数分かかることがあります)...${RESET}"
    local ready
    for i in $(seq 1 60); do
        ready=$(oc get keycloak keycloak -n keycloak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
        if [ "$ready" == "True" ]; then
            break
        fi
        sleep 10
    done
    if [ "$ready" != "True" ]; then
        echo -e "${RED}WARNING: Keycloak CR が Ready になりませんでした。'oc get keycloak keycloak -n keycloak -o yaml' で確認してください。処理は続行します。${RESET}" >&2
    else
        echo -e "${GREEN}  → Keycloak CR Ready${RESET}"
    fi
}

keycloak() {

    # 稼働中の Keycloak (Ready) があるときは Operator/DB/CR の構築をしない。
    # 別経路で構築済みの Keycloak の DB 設定を書き換えてしまうのを避け、
    # 以降の realm/client/user の REST セットアップだけを行う。
    if [ "$(oc get keycloak keycloak -n keycloak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "True" ]; then
        echo -e "${GREEN}Keycloak は稼働中のため、Operator/DB/CR の構築をスキップします${RESET}"
    else
        _ensure_keycloak_operator
    fi

    # ===== Keycloak 設定値 =====
    # SSO URL は DOMAIN_NAME から自動導出 (apps.<DOMAIN_NAME>)
    local SSO_URL="https://sso.apps.${DOMAIN_NAME}"
    local RHDH_BASE_URL="https://backstage-developer-hub-${RHDH_NAMESPACE}.apps.${DOMAIN_NAME}"

    # クライアント設定は secrets-rhdh.yaml と同期させること
    local REALM="rhdh"
    local CLIENT_ID="rhdh"
    local CLIENT_SECRET="yvoKhHeg1M29PwaAPnlmbt4Avw2OM6Cd"

    # テストユーザー（ワークショップ参加者用）
    # 形式: "username:password:email:firstName:lastName"
    local -a TEST_USERS=(
        "nmushino:password0:nmushino@redhat.com:Noraki:Mushino"
        "User1:password1:user1@example.com:Workshop:User1"
        "User2:password2:user2@example.com:Workshop:User2"
        "User3:password3:user3@example.com:Workshop:User3"
    )

    echo -e "${BLUE}Keycloak セットアップ開始${RESET}"
    echo -e "${YELLOW}SSO URL     : ${SSO_URL}${RESET}"
    echo -e "${YELLOW}RHDH URL    : ${RHDH_BASE_URL}${RESET}"
    echo -e "${YELLOW}Realm       : ${REALM}${RESET}"
    echo -e "-------------------------------------------"

    # Keycloak 管理者ユーザー名・パスワードの入力
    # (RHBK Operator のブートストラップ管理者名は "admin" 固定ではなく
    #  keycloak-initial-admin Secret の username で決まる。例: temp-admin 等)
    # 注意: bare な `local VAR` は環境変数からの値も空にシャドーイングしてしまうため、
    # 必ず `local VAR="${VAR:-}"` の形で既存の値を保持してから判定すること
    # 初回導入直後は keycloak-initial-admin Secret に operator 生成のブートストラップ
    # 管理者情報が入っているため、環境変数未指定でもまずそちらを優先して使う
    local _initial_admin_user _initial_admin_pass
    _initial_admin_user=$(oc get secret keycloak-initial-admin -n keycloak -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)
    _initial_admin_pass=$(oc get secret keycloak-initial-admin -n keycloak -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)

    local KEYCLOAK_ADMIN="${KEYCLOAK_ADMIN:-}"
    if [ -n "$KEYCLOAK_ADMIN" ]; then
        echo -e "${YELLOW}環境変数 KEYCLOAK_ADMIN を使用します: ${KEYCLOAK_ADMIN}${RESET}"
    elif [ -n "$_initial_admin_user" ]; then
        KEYCLOAK_ADMIN="$_initial_admin_user"
        echo -e "${YELLOW}keycloak-initial-admin Secret のユーザー名を使用します: ${KEYCLOAK_ADMIN}${RESET}"
    else
        read -rp "Keycloak 管理者ユーザー名を入力してください [admin]: " KEYCLOAK_ADMIN
        KEYCLOAK_ADMIN="${KEYCLOAK_ADMIN:-admin}"
    fi

    local KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-}"
    if [ -n "$KEYCLOAK_ADMIN_PASSWORD" ]; then
        echo -e "${YELLOW}環境変数 KEYCLOAK_ADMIN_PASSWORD を使用します${RESET}"
    elif [ -n "$_initial_admin_pass" ]; then
        KEYCLOAK_ADMIN_PASSWORD="$_initial_admin_pass"
        echo -e "${YELLOW}keycloak-initial-admin Secret のパスワードを使用します${RESET}"
    else
        read -rsp "Keycloak 管理者パスワードを入力してください: " KEYCLOAK_ADMIN_PASSWORD
        echo ""
    fi

    # ===== Step 1: admin トークン取得 =====
    echo -e "${BLUE}[1/4] admin トークン取得中...${RESET}"
    local ADMIN_TOKEN
    ADMIN_TOKEN=$(curl -sk -X POST \
        "${SSO_URL}/realms/master/protocol/openid-connect/token" \
        -d "grant_type=password" \
        -d "client_id=admin-cli" \
        -d "username=${KEYCLOAK_ADMIN}" \
        -d "password=${KEYCLOAK_ADMIN_PASSWORD}" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('access_token',''))" 2>/dev/null)

    if [ -z "$ADMIN_TOKEN" ]; then
        echo -e "${RED}ERROR: admin トークン取得失敗。URL・ユーザー名(${KEYCLOAK_ADMIN})・パスワードを確認してください。${RESET}" >&2
        echo -e "${YELLOW}  ヒント: RHBK Operator のブートストラップ管理者名は次で確認できます:${RESET}" >&2
        echo -e "${YELLOW}    oc get secret keycloak-initial-admin -n keycloak -o jsonpath='{.data.username}' | base64 -d${RESET}" >&2
        exit 1
    fi
    echo -e "${GREEN}OK: admin トークン取得成功${RESET}"

    # ===== Step 2: rhdh レルム作成 =====
    echo -e "${BLUE}[2/4] ${REALM} レルム作成中...${RESET}"
    local HTTP_CODE
    HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" -X POST \
        "${SSO_URL}/admin/realms" \
        -H "Authorization: Bearer ${ADMIN_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "{
            \"realm\": \"${REALM}\",
            \"enabled\": true,
            \"displayName\": \"RHDH\",
            \"registrationAllowed\": false
        }")

    case "$HTTP_CODE" in
        201) echo -e "${GREEN}OK: ${REALM} レルム作成成功${RESET}" ;;
        409) echo -e "${YELLOW}SKIP: ${REALM} レルムは既に存在します${RESET}" ;;
        *)   echo -e "${RED}ERROR: レルム作成失敗 (HTTP ${HTTP_CODE})${RESET}" >&2; exit 1 ;;
    esac

    # ===== Step 3: rhdh クライアント作成 =====
    echo -e "${BLUE}[3/4] ${CLIENT_ID} クライアント作成中...${RESET}"
    HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" -X POST \
        "${SSO_URL}/admin/realms/${REALM}/clients" \
        -H "Authorization: Bearer ${ADMIN_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "{
            \"clientId\": \"${CLIENT_ID}\",
            \"secret\": \"${CLIENT_SECRET}\",
            \"enabled\": true,
            \"protocol\": \"openid-connect\",
            \"publicClient\": false,
            \"standardFlowEnabled\": true,
            \"directAccessGrantsEnabled\": true,
            \"redirectUris\": [
                \"${RHDH_BASE_URL}/*\",
                \"http://localhost:7007/*\"
            ],
            \"webOrigins\": [
                \"${RHDH_BASE_URL}\",
                \"http://localhost:7007\"
            ]
        }")

    case "$HTTP_CODE" in
        201) echo -e "${GREEN}OK: ${CLIENT_ID} クライアント作成成功${RESET}" ;;
        409) echo -e "${YELLOW}SKIP: ${CLIENT_ID} クライアントは既に存在します${RESET}" ;;
        *)   echo -e "${RED}ERROR: クライアント作成失敗 (HTTP ${HTTP_CODE})${RESET}" >&2; exit 1 ;;
    esac

    # ===== Step 4: テストユーザー作成 =====
    echo -e "${BLUE}[4/4] テストユーザー作成中 (${#TEST_USERS[@]}件)...${RESET}"
    local user_entry username password email first_name last_name
    for user_entry in "${TEST_USERS[@]}"; do
        IFS=':' read -r username password email first_name last_name <<< "${user_entry}"

        HTTP_CODE=$(curl -sk -o /dev/null -w "%{http_code}" -X POST \
            "${SSO_URL}/admin/realms/${REALM}/users" \
            -H "Authorization: Bearer ${ADMIN_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "{
                \"username\": \"${username}\",
                \"email\": \"${email}\",
                \"enabled\": true,
                \"emailVerified\": true,
                \"firstName\": \"${first_name}\",
                \"lastName\": \"${last_name}\",
                \"credentials\": [{
                    \"type\": \"password\",
                    \"value\": \"${password}\",
                    \"temporary\": false
                }]
            }")

        case "$HTTP_CODE" in
            201)
                echo -e "${GREEN}OK: ユーザー ${username} 作成成功${RESET}"
                ;;
            409)
                # 既に存在する場合は、TEST_USERS の内容(email/氏名/パスワード)で
                # 上書き更新する。username で作成した際のズレ(例: 過去に別メールで
                # 作成済みだった等)を再実行のたびに解消できるようにするため
                local existing_id
                existing_id=$(curl -sk -G \
                    "${SSO_URL}/admin/realms/${REALM}/users" \
                    -H "Authorization: Bearer ${ADMIN_TOKEN}" \
                    --data-urlencode "username=${username}" \
                    --data-urlencode "exact=true" \
                    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d[0]['id'] if d else '')" 2>/dev/null)

                if [ -z "$existing_id" ]; then
                    echo -e "${RED}ERROR: ユーザー ${username} のID取得に失敗しました${RESET}" >&2
                    exit 1
                fi

                local update_code
                update_code=$(curl -sk -o /dev/null -w "%{http_code}" -X PUT \
                    "${SSO_URL}/admin/realms/${REALM}/users/${existing_id}" \
                    -H "Authorization: Bearer ${ADMIN_TOKEN}" \
                    -H "Content-Type: application/json" \
                    -d "{
                        \"email\": \"${email}\",
                        \"enabled\": true,
                        \"emailVerified\": true,
                        \"firstName\": \"${first_name}\",
                        \"lastName\": \"${last_name}\"
                    }")

                local pw_code
                pw_code=$(curl -sk -o /dev/null -w "%{http_code}" -X PUT \
                    "${SSO_URL}/admin/realms/${REALM}/users/${existing_id}/reset-password" \
                    -H "Authorization: Bearer ${ADMIN_TOKEN}" \
                    -H "Content-Type: application/json" \
                    -d "{
                        \"type\": \"password\",
                        \"value\": \"${password}\",
                        \"temporary\": false
                    }")

                if [ "$update_code" == "204" ] && [ "$pw_code" == "204" ]; then
                    echo -e "${GREEN}UPDATE: ユーザー ${username} は既存のため属性(email等)とパスワードを更新しました${RESET}"
                else
                    echo -e "${RED}ERROR: ユーザー ${username} の更新に失敗しました (profile:${update_code} password:${pw_code})${RESET}" >&2
                    exit 1
                fi
                ;;
            *)
                echo -e "${RED}ERROR: ユーザー ${username} 作成失敗 (HTTP ${HTTP_CODE})${RESET}" >&2
                exit 1
                ;;
        esac
    done

    echo ""
    echo -e "${GREEN}=== Keycloak セットアップ完了 ===${RESET}"
    echo -e "${GREEN}ログイン URL : ${RHDH_BASE_URL}${RESET}"
    echo -e "${GREEN}ユーザー一覧:${RESET}"
    for user_entry in "${TEST_USERS[@]}"; do
        IFS=':' read -r username password email first_name last_name <<< "${user_entry}"
        echo -e "${GREEN}  ${username} / ${password}${RESET}"
    done
    echo -e "${GREEN}OIDC metadata: ${SSO_URL}/realms/${REALM}/.well-known/openid-configuration${RESET}"
}

setup() {

    echo -e "${BLUE}セットアップ開始...${RESET}"

    # プロジェクトが既に存在する場合はスキップ
    oc new-project "$RHDH_NAMESPACE" 2>/dev/null \
        || echo -e "${YELLOW}Project $RHDH_NAMESPACE already exists.${RESET}"
    oc new-project rhdh-operator 2>/dev/null \
        || echo -e "${YELLOW}Project rhdh-operator already exists.${RESET}"
    oc new-project "$OM_NAMESPACE" 2>/dev/null \
        || echo -e "${YELLOW}Project $OM_NAMESPACE already exists.${RESET}"

    # オペレータが準備できるまで待機（固定sleep廃止）
    echo -e "${BLUE}オペレータの準備を待機中...${RESET}"
    oc wait --for=condition=Available deployment --all -n rhdh-operator \
        --timeout=120s 2>/dev/null || true

    # Operator の導入は Ansible (droneshop.sh up の operators ステージ)。ここでは入れない
    if ! oc get crd backstages.rhdh.redhat.com &>/dev/null; then
        echo -e "${RED}ERROR: Developer Hub (RHDH) Operator が入っていません。先に、Ansible で入れてください: ./droneshop.sh up --only operators (または ansible-playbook playbooks/operators.yml -e site=DH)${RESET}" >&2
        exit 1
    fi

    echo -e "${GREEN}セットアップ完了${RESET}"
}

pipeline() {
    local APP_NAME="${2:-quarkusdroneshop-reward}"
    local NAMESPACE="${3:-quarkusdroneshop-cicd}"
    local GIT_OWNER="${4:-quarkusdroneshop}"
    local PIPELINE_FILE="$REPO_ROOT/../tekton-pipelines/${APP_NAME}/pipeline/deploy-pipeline.yaml"
    # アプリのリポジトリの中に Pipeline があれば、そちらを優先する (無ければ tekton-pipelines の定義)
    local REPO_PIPELINE_FILE="$REPO_ROOT/../${APP_NAME}/pipeline/${APP_NAME}/pipeline/deploy-pipeline.yaml"
    if [ -f "$REPO_PIPELINE_FILE" ]; then
        PIPELINE_FILE="$REPO_PIPELINE_FILE"
    fi

    echo -e "${BLUE}Pipeline セットアップ: ${APP_NAME} in ${NAMESPACE}${RESET}"

    oc new-project "$NAMESPACE" 2>/dev/null \
        || echo -e "${YELLOW}Project $NAMESPACE already exists.${RESET}"

    if [ -f "$PIPELINE_FILE" ]; then
        sed "s/\${{ values.app_name }}/${APP_NAME}/g" "$PIPELINE_FILE" \
            | oc delete -f - -n "$NAMESPACE" --ignore-not-found || true
        sed "s/\${{ values.app_name }}/${APP_NAME}/g" "$PIPELINE_FILE" \
            | oc create -f - -n "$NAMESPACE"
        echo -e "${GREEN}Pipeline applied from ${PIPELINE_FILE}${RESET}"
    else
        echo -e "${YELLOW}Pipeline file not found: ${PIPELINE_FILE}${RESET}"
        echo -e "${YELLOW}Applying inline pipeline definition...${RESET}"
        oc apply -n "$NAMESPACE" -f - <<PIPELINEEOF
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: ${APP_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: ${APP_NAME}
spec:
  params:
    - default: latest
      description: Image Tag Value
      name: IMAGE_TAG
      type: string
  workspaces:
    - name: shared-workspace
    - name: dependency-check-cache
  tasks:
    - name: fetch-repository
      params:
        - name: url
          value: "https://github.com/${GIT_OWNER}/${APP_NAME}"
        - name: subdirectory
          value: ''
        - name: deleteExisting
          value: 'true'
      taskRef:
        kind: Task
        name: git-clone
      workspaces:
        - name: output
          workspace: shared-workspace
    - name: semgrep-scan
      runAfter: [fetch-repository]
      taskRef:
        kind: Task
        name: semgrep-scan
      params:
        - name: RULES
          value: "p/java,p/owasp-top-ten,p/secrets"
        - name: FAIL_ON_FINDINGS
          value: "false"
      workspaces:
        - name: source
          workspace: shared-workspace
    - name: maven-run
      runAfter: [semgrep-scan]
      taskRef:
        kind: Task
        name: maven-no-settings21
      params:
        - name: CONTEXT_DIR
          value: .
        - name: GOALS
          value: "clean verify -Dquarkus.package.jar.type=uber-jar"
      workspaces:
        - name: source
          workspace: shared-workspace
    - name: push-oc-apps
      runAfter: [maven-run]
      taskRef:
        name: push-app-task
      params:
        - name: SCRIPT
          value: |
            #!/bin/bash
            set -e
            APP=${APP_NAME}
            NS="${DEMO_NS:-quarkusdroneshop-demo}"
            oc delete all -l app=\$APP -n \$NS || true
            oc delete bc/quarkusdroneshop-\$APP -n \$NS || true

            RUNNER_JAR=\$(ls target/*-runner.jar | head -1)
            oc new-build --binary --name=quarkusdroneshop-\$APP --docker-image=registry.access.redhat.com/ubi8/openjdk-21:1.20 -n \$NS
            oc start-build quarkusdroneshop-\$APP --from-file="\$RUNNER_JAR" --follow -n \$NS
            oc new-app quarkusdroneshop-\$APP --name=quarkusdroneshop-\$APP --allow-missing-images -n \$NS
      workspaces:
        - name: source
          workspace: shared-workspace
PIPELINEEOF
    fi

    # PVC作成
    oc apply -n "$NAMESPACE" -f - <<PVCEOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${APP_NAME}-shared-workspace-pvc
  namespace: ${NAMESPACE}
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 5Gi
PVCEOF

    echo -e "${GREEN}Pipeline / PVC セットアップ完了${RESET}"
}

_set_github_token() {
    # secrets-rhdh Secret の GITHUB_TOKEN を直接 patch する (secrets-rhdh.yaml には
    # 意図的に含まれないため、この関数だけが唯一の設定・更新手段)。
    # $1 = トークン, $2 = "restart" なら Deployment を再起動して反映まで待つ
    local _token="$1"
    local _restart="${2:-restart}"

    # ターミナルの貼り付け処理の不具合等で read が同じトークンを複数回
    # 連結して受け取ってしまうことがあり (例: "ghp_xxxghp_xxxghp_xxx")、
    # 気付かずそのまま Secret に反映すると 401 Unauthorized の原因調査に
    # 時間を溶かすことになる。GitHub PAT の形式・長さを軽く検証して弾く。
    if ! [[ "$_token" =~ ^(ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{20,}$ ]]; then
        echo -e "${RED}ERROR: 入力されたトークンの形式が不正です (ghp_.../github_pat_... 等の形式ではありません)。${RESET}" >&2
        echo -e "${RED}       貼り付け時に文字列が重複していないか確認してください。${RESET}" >&2
        return 1
    fi
    if [ "${#_token}" -gt 255 ]; then
        echo -e "${RED}ERROR: トークンが異常に長いです (${#_token}文字)。貼り付け時に重複している可能性があります。${RESET}" >&2
        return 1
    fi

    echo -e "${BLUE}Secret (GITHUB_TOKEN) を更新中...${RESET}"
    oc patch secret secrets-rhdh \
        -n "$RHDH_NAMESPACE" \
        --type=merge \
        -p "{\"stringData\":{\"GITHUB_TOKEN\":\"${_token}\"}}"

    if [ "$_restart" = "restart" ]; then
        echo -e "${BLUE}Deployment を再起動中...${RESET}"
        oc rollout restart deployment/backstage-developer-hub \
            -n "$RHDH_NAMESPACE"

        oc rollout status deployment/backstage-developer-hub \
            -n "$RHDH_NAMESPACE" \
            --timeout=900s
    fi

    echo -e "${GREEN}GitHub Token の更新完了${RESET}"
}

# deploy() から呼ばれる。secrets-rhdh Secret に GITHUB_TOKEN が既に設定されていれば
# 何もしない (再デプロイのたびに再入力を求めない)。未設定の場合のみ、環境変数
# GITHUB_TOKEN があればそれを使い、無ければ対話的に入力を求めて設定する。
# scaffolder の GitHub 連携 (リポジトリ作成/push) に必須のため、未設定のまま
# デプロイを完了させると "No token available for host: github.com" で
# テンプレート実行が必ず失敗する。
_ensure_github_token() {
    local _current
    _current=$(oc get secret secrets-rhdh -n "$RHDH_NAMESPACE" \
        -o jsonpath='{.data.GITHUB_TOKEN}' 2>/dev/null || echo "")

    if [ -n "$_current" ]; then
        echo -e "${GREEN}  → GITHUB_TOKEN は設定済みです (再入力不要)${RESET}"
        return 0
    fi

    echo -e "${YELLOW}GITHUB_TOKEN が未設定です。scaffolder の GitHub 連携に必須のため、ここで設定します。${RESET}"

    local NEW_TOKEN
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        NEW_TOKEN="$GITHUB_TOKEN"
        echo -e "${YELLOW}環境変数 GITHUB_TOKEN を使用します${RESET}"
    elif [ "${ASSUME_YES:-}" = "1" ]; then
        echo -e "${RED}ERROR: GITHUB_TOKEN が未設定です。clusters.env の GITHUB_TOKEN か、gh auth login を設定して、再実行してください (非対話実行のため、入力は求めません)${RESET}" >&2
        return 1
    else
        read -rsp "GitHub Token を入力してください (repo, workflow スコープが必要 / ghp_...): " NEW_TOKEN
        echo ""
    fi

    if [ -z "$NEW_TOKEN" ]; then
        echo -e "${RED}ERROR: Token が入力されていません。GITHUB_TOKEN を後で設定する場合は以下を実行してください:${RESET}" >&2
        echo -e "${RED}       ./script/developer-hub.sh regithubtoken${RESET}" >&2
        return 1
    fi

    # Deployment 再起動は deploy() 側の最終ロールアウト待機で一括して行われるため、
    # ここでは Secret への反映のみ (二重に再起動しない)。
    _set_github_token "$NEW_TOKEN" "norestart"
}

regithubtoken() {
    local NEW_TOKEN
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        NEW_TOKEN="$GITHUB_TOKEN"
        echo -e "${YELLOW}環境変数 GITHUB_TOKEN を使用します${RESET}"
    else
        read -rsp "新しい GitHub Token を入力してください (ghp_...): " NEW_TOKEN
        echo ""
    fi

    if [ -z "$NEW_TOKEN" ]; then
        echo -e "${RED}ERROR: Token が入力されていません${RESET}" >&2
        exit 1
    fi

    _set_github_token "$NEW_TOKEN" "restart"
}

target_token() {
    local TARGET_DOMAIN="${2:-}"
    local TARGET_NAMESPACE="${3:-quarkusdroneshop-cicd}"
    local SA_NAME="rhdh-proxy"
    local SECRET_NAME="rhdh-proxy-token"

    if [ -z "$TARGET_DOMAIN" ]; then
        echo -e "${RED}使用方法: $0 target-token <cluster-domain>${RESET}" >&2
        echo -e "${YELLOW}例: $0 target-token ocp.mnlq9.sandbox1332.opentlc.com${RESET}" >&2
        exit 1
    fi

    # ターゲットクラスターにログインする前に現在のRHDHクラスターのURLを保存
    local RHDH_API
    RHDH_API=$(oc whoami --show-server)

    local TARGET_API="https://api.${TARGET_DOMAIN}:6443"
    echo -e "${BLUE}ターゲットクラスターにログイン: ${TARGET_API}${RESET}"
    oc login "$TARGET_API" -u admin

    echo -e "${BLUE}rhdh-proxy RBAC (SA / ClusterRole / ClusterRoleBinding / Secret) を適用中...${RESET}"
    oc apply -f "$REPO_ROOT/openshift/rhdh-plugin-sa.yaml" \
        && echo -e "${GREEN}RBAC 適用済み${RESET}" \
        || { echo -e "${RED}RBAC 適用失敗${RESET}" >&2; exit 1; }

    echo -e "${BLUE}トークンが生成されるまで待機中...${RESET}"
    for i in $(seq 1 20); do
        TOKEN=$(oc get secret "$SECRET_NAME" -n "$TARGET_NAMESPACE" \
            -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)
        if [ -n "$TOKEN" ]; then
            break
        fi
        sleep 2
    done

    if [ -z "$TOKEN" ]; then
        echo -e "${RED}トークンの取得に失敗しました${RESET}" >&2
        exit 1
    fi

    echo ""
    echo -e "${GREEN}========================================${RESET}"
    echo -e "${GREEN}トークン取得成功${RESET}"
    echo -e "${GREEN}========================================${RESET}"
    echo -e "${YELLOW}TARGET_K8S_CLUSTER_URL: ${TARGET_API}${RESET}"
    echo -e "${YELLOW}TARGET_K8S_CLUSTER_TOKEN: ${TOKEN}${RESET}"
    echo ""

    # secrets-rhdh.yaml を自動更新するか確認
    read -rp "secrets-rhdh.yaml を自動更新して RHDH に適用しますか？ [y/N]: " APPLY
    if [[ "$APPLY" =~ ^[Yy]$ ]]; then
        sed -i.bak \
            -e "s|TARGET_K8S_CLUSTER_URL: \"[^\"]*\"|TARGET_K8S_CLUSTER_URL: \"${TARGET_API}\"|" \
            -e "s|TARGET_K8S_CLUSTER_TOKEN: \"[^\"]*\"|TARGET_K8S_CLUSTER_TOKEN: \"${TOKEN}\"|" \
            "$REPO_ROOT/openshift/secrets-rhdh.yaml"
        rm -f "$REPO_ROOT/openshift/secrets-rhdh.yaml.bak"

        # RHDHクラスターに戻って適用
        echo -e "${BLUE}RHDHクラスター (${RHDH_API}) に切り替えて適用中...${RESET}"
        oc login "$RHDH_API" -u admin 2>/dev/null || true
        oc patch secret secrets-rhdh -n "$RHDH_NAMESPACE" \
            --type=merge \
            -p "{\"stringData\":{\"TARGET_K8S_CLUSTER_URL\":\"${TARGET_API}\",\"TARGET_K8S_CLUSTER_TOKEN\":\"${TOKEN}\"}}"
        oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE"
        echo -e "${GREEN}RHDH への適用完了（バックグラウンドで再起動中）${RESET}"
    else
        echo -e "${YELLOW}手動で secrets-rhdh.yaml を更新してください${RESET}"
    fi
}

# droneshop.sh から呼ぶ場合は SITE_KUBECONFIG_{A,B,C} / SITE_DOMAIN_{A,B,C} を渡すと、
# oc login (パスワード入力) の代わりにサイトごとの kubeconfig でクラスターを切り替える。
_system_token_one() {
    local _kv="SITE_KUBECONFIG_${2}"
    local _saved_set=0 _saved=""
    if [ -n "${KUBECONFIG+x}" ]; then _saved_set=1; _saved="$KUBECONFIG"; fi
    if [ -n "${!_kv:-}" ]; then export KUBECONFIG="${!_kv}"; fi
    local rc=0
    _system_token_one_body "$@" || rc=$?
    if [ "$_saved_set" = 1 ]; then export KUBECONFIG="$_saved"; else unset KUBECONFIG; fi
    return $rc
}

_system_token_one_body() {
    # 1クラスター分のトークン取得処理（bash 3.x 互換）
    local CLUSTER_NAME="$1"
    local KEY="$2"
    local SA_NAME="rhdh-k8s-plugin"
    local SECRET_NAME="rhdh-k8s-plugin-sa-token"
    local CICD_NS="quarkusdroneshop-cicd"
    local SECRETS_FILE="$REPO_ROOT/openshift/secrets-rhdh.yaml"

    # 現在の設定値をデフォルト表示
    local CURRENT_URL
    CURRENT_URL=$(grep "K8S_CLUSTER_URL_${KEY}:" "$SECRETS_FILE" 2>/dev/null \
        | sed 's/.*"https:\/\/api\.\([^"]*\):6443".*/\1/' || true)
    local _dv="SITE_DOMAIN_${KEY}" _kv="SITE_KUBECONFIG_${KEY}"
    _ask_preset INPUT_DOMAIN "${CLUSTER_NAME} (システム${KEY}) のドメイン [${CURRENT_URL:-未設定}]: " "${!_dv:-}"

    local DOMAIN
    if [ -n "$INPUT_DOMAIN" ]; then
        DOMAIN="$INPUT_DOMAIN"
    elif [ -n "$CURRENT_URL" ]; then
        DOMAIN="$CURRENT_URL"
        echo -e "${YELLOW}  → 現在の設定を使用: ${CURRENT_URL}${RESET}"
    else
        echo -e "${YELLOW}${CLUSTER_NAME}: ドメイン未指定のためスキップします${RESET}"
        return 0
    fi

    local API_URL="https://api.${DOMAIN}:6443"
    echo -e "${BLUE}=== ${CLUSTER_NAME} (${API_URL}) ===${RESET}"
    if [ -n "${!_kv:-}" ]; then
        # kubeconfig 切替済み (呼び出し元ラッパーで設定)。ログイン状態だけ確認する
        oc whoami &>/dev/null || {
            echo -e "${RED}${CLUSTER_NAME}: kubeconfig (${!_kv}) が未ログインです。スキップします${RESET}"
            return 0
        }
    else
        oc login "$API_URL" -u admin --insecure-skip-tls-verify 2>/dev/null || {
            echo -e "${RED}${CLUSTER_NAME} へのログインに失敗しました。スキップします${RESET}"
            return 0
        }
    fi

    oc create serviceaccount "$SA_NAME" -n "$CICD_NS" 2>/dev/null || true
    oc adm policy add-cluster-role-to-user cluster-admin -z "$SA_NAME" -n "$CICD_NS" 2>/dev/null || true

    oc apply -n "$CICD_NS" -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${SECRET_NAME}
  namespace: ${CICD_NS}
  annotations:
    kubernetes.io/service-account.name: ${SA_NAME}
type: kubernetes.io/service-account-token
EOF

    local TOKEN=""
    for i in $(seq 1 20); do
        TOKEN=$(oc get secret "$SECRET_NAME" -n "$CICD_NS" \
            -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || true)
        [ -n "$TOKEN" ] && break
        sleep 2
    done

    if [ -z "$TOKEN" ]; then
        echo -e "${RED}${CLUSTER_NAME} のトークン取得に失敗しました${RESET}"
        return 0
    fi

    echo -e "${GREEN}${CLUSTER_NAME} トークン取得成功${RESET}"
    sed -i.bak \
        -e "s|K8S_CLUSTER_URL_${KEY}: \"[^\"]*\"|K8S_CLUSTER_URL_${KEY}: \"${API_URL}\"|" \
        -e "s|K8S_CLUSTER_TOKEN_${KEY}: \"[^\"]*\"|K8S_CLUSTER_TOKEN_${KEY}: \"${TOKEN}\"|" \
        "$SECRETS_FILE"
    rm -f "${SECRETS_FILE}.bak"
    echo -e "${GREEN}secrets-rhdh.yaml の ${CLUSTER_NAME} 設定を更新しました${RESET}"
}

system_token() {
    # 各システムクラスターの SA トークンを取得して secrets-rhdh.yaml を更新する
    # クラスター URL はプロビジョニングごとに変わるため実行時に入力する
    local SECRETS_FILE="$REPO_ROOT/openshift/secrets-rhdh.yaml"
    local RHDH_API
    RHDH_API=$(oc whoami --show-server)

    echo -e "${YELLOW}クラスタードメインを入力してください（例: ocp.hnkwm.sandbox225.opentlc.com）${RESET}"
    echo -e "${YELLOW}スキップする場合は Enter を押してください${RESET}"
    echo ""

    _system_token_one "a-cluster" "A"
    _system_token_one "b-cluster" "B"
    _system_token_one "c-cluster" "C"

    echo ""
    echo -e "${BLUE}RHDHクラスター (${RHDH_API}) に切り替えて適用中...${RESET}"
    if [ -z "${SITE_KUBECONFIG_A:-}${SITE_KUBECONFIG_B:-}${SITE_KUBECONFIG_C:-}" ]; then
        oc login "$RHDH_API" -u admin --insecure-skip-tls-verify 2>/dev/null || true
    fi
    oc apply -f "$SECRETS_FILE" -n "$RHDH_NAMESPACE"
    _apply_scaffolder_secret || exit 1

    # secrets-rhdh.yaml にはハードコードされた既定のDBパスワードが含まれており、
    # 上のoc applyで再びPostgreSQL Operatorの実パスワードと食い違ってしまう
    # (backstage-backend が 'password authentication failed' でクラッシュループする)
    # ため、適用直後に自動修正する。
    _check_db_password_match

    [ "${RHDH_HOLD:-0}" = 1 ] || _restart_unless_booted
    echo -e "${GREEN}全クラスターのトークン設定完了${RESET}"
}

update_plugin() {

    oc project "$RHDH_NAMESPACE"

    # 2.1 稼働中のクラスタでこのコマンドを実行すると、1.10 版の dynamic-plugins ConfigMap で
    # 2.1 版が上書きされ、OIDC モジュールが無効になってログインできなくなる。止める。
    local running_image
    running_image=$(oc get deployment backstage-developer-hub -n "$RHDH_NAMESPACE" \
        -o jsonpath='{.spec.template.spec.containers[?(@.name=="backstage-backend")].image}' 2>/dev/null || true)
    if [[ "$running_image" == *":2.1"* ]] && [ "${FORCE_UPDATE_PLUGIN:-}" != "1" ]; then
        echo -e "${RED}エラー: このクラスタの RHDH は 2.1 ($running_image) です。update-plugin は 1.10 用です。${RESET}" >&2
        echo -e "${YELLOW}  → ./script/developer-hub.sh update-plugin-21 を使ってください。${RESET}" >&2
        echo -e "${YELLOW}  (承知の上で実行する場合のみ FORCE_UPDATE_PLUGIN=1)${RESET}" >&2
        exit 1
    fi

    local dynamic_plugins_yaml="$REPO_ROOT/openshift/dynamic-plugins-rhdh.yaml"

    echo -e "${BLUE}[1/5] プラグインをビルド中...${RESET}"
    (
        export NVM_DIR="$HOME/.nvm"
        # shellcheck disable=SC1091
        [ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh"
        nvm use 22 2>/dev/null || true

        local dh_dir="$REPO_ROOT/../developerhub-skeleton/developerhub"
        cd "$dh_dir"

        # test-report ビルド
        mkdir -p dist-types/plugins/test-report
        npx tsc -p plugins/test-report/tsconfig.json \
            --declaration --emitDeclarationOnly \
            --outDir dist-types/plugins/test-report \
            --skipLibCheck 2>/dev/null || true
        yarn workspace @internal/plugin-test-report build
        cd "$dh_dir/plugins/test-report"
        npx --yes @red-hat-developer-hub/cli@latest plugin export

        # scalprum バンドルに埋め込まれたクラスタドメイン表を現在のクラスタに合わせる
        python3 "$REPO_ROOT/script/patch-test-report-domains.py" \
            "$dh_dir/plugins/test-report/dist-dynamic/dist-scalprum/static" "$REPO_ROOT/openshift/secrets-rhdh.yaml" || true

        # data-catalog ビルド（backstage-cli を直接実行）
        cd "$dh_dir/plugins/data-catalog"
        "$dh_dir/node_modules/.bin/backstage-cli" package build
        npx --yes @red-hat-developer-hub/cli@latest plugin export

        # kafka-topic-request-scaffolder-actions ビルド
        cd "$dh_dir"
        mkdir -p dist-types/plugins/kafka-topic-request-scaffolder-actions
        npx tsc -p plugins/kafka-topic-request-scaffolder-actions/tsconfig.json \
            --declaration --emitDeclarationOnly \
            --outDir dist-types/plugins/kafka-topic-request-scaffolder-actions \
            --skipLibCheck 2>/dev/null || true
        cd "$dh_dir/plugins/kafka-topic-request-scaffolder-actions"
        "$dh_dir/node_modules/.bin/backstage-cli" package build
        npx --yes @red-hat-developer-hub/cli@latest plugin export

        # skupper-console ビルド
        cd "$dh_dir/plugins/skupper-console"
        "$dh_dir/node_modules/.bin/backstage-cli" package build
        npx --yes @red-hat-developer-hub/cli@latest plugin export
    )
    echo -e "${GREEN}  → ビルド完了${RESET}"

    echo -e "${BLUE}[2/5] カスタムイメージをビルド中...${RESET}"
    local build_dir
    build_dir="$(cd "$REPO_ROOT/../developerhub-skeleton/developerhub" && pwd)"
    _stage_tarballs "$build_dir"
    oc delete pod -A --field-selector=status.phase=Succeeded --ignore-not-found 2>/dev/null || true
    local build_name ctx
    ctx=$(_make_build_context "$build_dir" dockerfile-rhdh) || exit 1
    build_name=$(oc start-build rhdh-hub-custom -n "$RHDH_NAMESPACE" --from-dir="$ctx" -o name)
    rm -rf "$ctx"
    _cleanup_tarballs "$build_dir"
    echo -e "${GREEN}  → ビルド開始: ${build_name}${RESET}"
    oc wait --for=condition=complete "$build_name" -n "$RHDH_NAMESPACE" --timeout=1800s || \
        { oc logs "$build_name" -n "$RHDH_NAMESPACE" --tail=20 2>/dev/null; exit 1; }
    echo -e "${GREEN}  → イメージビルド完了${RESET}"

    echo -e "${BLUE}[3/5] プラグインサーバーを適用・再起動してtgzを再生成中...${RESET}"
    oc apply -f "$REPO_ROOT/openshift/plugin-server.yaml" -n "$RHDH_NAMESPACE" 2>/dev/null || \
        oc replace -f "$REPO_ROOT/openshift/plugin-server.yaml" -n "$RHDH_NAMESPACE"
    oc rollout restart deployment/plugin-proxy-server -n "$RHDH_NAMESPACE"
    oc rollout status deployment/plugin-proxy-server -n "$RHDH_NAMESPACE" --timeout=180s
    local server_pod
    server_pod=$(oc get pod -n "$RHDH_NAMESPACE" -l app=plugin-proxy-server \
        --no-headers 2>/dev/null | grep "1/1.*Running" | grep -v Terminating | awk '{print $1}' | head -1)
    [ -z "$server_pod" ] && echo -e "${RED}エラー: プラグインサーバーのポッドが見つかりません${RESET}" && exit 1
    echo -e "${GREEN}  → プラグインサーバー起動: ${server_pod}${RESET}"

    echo -e "${BLUE}[4/5] integrity ハッシュを計算中...${RESET}"
    local hash_test_report hash_data_catalog hash_kafka_topic_request_scaffolder_actions hash_skupper_console
    hash_test_report=$(oc exec -n "$RHDH_NAMESPACE" "$server_pod" -- sh -c \
        'sha512sum /tarball/internal-plugin-test-report-dynamic-0.1.0.tgz | awk "{print \$1}" | xxd -r -p | base64 -w0')
    hash_data_catalog=$(oc exec -n "$RHDH_NAMESPACE" "$server_pod" -- sh -c \
        'sha512sum /tarball/internal-plugin-data-catalog-dynamic-0.1.0.tgz | awk "{print \$1}" | xxd -r -p | base64 -w0')
    hash_kafka_topic_request_scaffolder_actions=$(oc exec -n "$RHDH_NAMESPACE" "$server_pod" -- sh -c \
        'sha512sum /tarball/internal-plugin-kafka-topic-request-scaffolder-actions-dynamic-0.1.0.tgz | awk "{print \$1}" | xxd -r -p | base64 -w0')
    hash_skupper_console=$(oc exec -n "$RHDH_NAMESPACE" "$server_pod" -- sh -c \
        'sha512sum /tarball/internal-plugin-skupper-console-dynamic-0.1.0.tgz | awk "{print \$1}" | xxd -r -p | base64 -w0')
    local integrity_test_report="sha512-${hash_test_report}"
    local integrity_data_catalog="sha512-${hash_data_catalog}"
    local integrity_kafka_topic_request_scaffolder_actions="sha512-${hash_kafka_topic_request_scaffolder_actions}"
    local integrity_skupper_console="sha512-${hash_skupper_console}"
    echo -e "${GREEN}  → test-report integrity: ${integrity_test_report}${RESET}"
    echo -e "${GREEN}  → data-catalog integrity: ${integrity_data_catalog}${RESET}"
    echo -e "${GREEN}  → kafka-topic-request-scaffolder-actions integrity: ${integrity_kafka_topic_request_scaffolder_actions}${RESET}"
    echo -e "${GREEN}  → skupper-console integrity: ${integrity_skupper_console}${RESET}"

    echo -e "${BLUE}[5/5] dynamic-plugins-rhdh.yaml の integrity を更新して RHDH を再起動中...${RESET}"

    # test-report の integrity を更新（tgzファイル名の次の行のみ置換）
    python3 - "$dynamic_plugins_yaml" "$integrity_test_report" "$integrity_data_catalog" "$integrity_kafka_topic_request_scaffolder_actions" "$integrity_skupper_console" <<'PYEOF'
import sys, re

yaml_file = sys.argv[1]
hash_test = sys.argv[2]
hash_data = sys.argv[3]
hash_kafka_topic_request_scaffolder_actions = sys.argv[4]
hash_skupper_console = sys.argv[5]

with open(yaml_file) as f:
    content = f.read()

# test-report ブロック内の integrity を更新（package行からdisabled行の後のintegrity行）
content = re.sub(
    r"(internal-plugin-test-report[^\n]*\n(?:[^\n]*\n){0,3}?\s*integrity:)\s*'[^']*'",
    lambda m: m.group(1) + f" '{hash_test}'",
    content
)
# data-catalog ブロック内の integrity を更新
content = re.sub(
    r"(internal-plugin-data-catalog[^\n]*\n(?:[^\n]*\n){0,3}?\s*integrity:)\s*'[^']*'",
    lambda m: m.group(1) + f" '{hash_data}'",
    content
)
# kafka-topic-request-scaffolder-actions ブロック内の integrity を更新し、ビルド済みになったので disabled: false にする
content = re.sub(
    r"(internal-plugin-kafka-topic-request-scaffolder-actions[^\n]*\n)\s*disabled:\s*true",
    lambda m: m.group(1) + "        disabled: false",
    content
)
content = re.sub(
    r"(internal-plugin-kafka-topic-request-scaffolder-actions[^\n]*\n(?:[^\n]*\n){0,3}?\s*integrity:)\s*'[^']*'",
    lambda m: m.group(1) + f" '{hash_kafka_topic_request_scaffolder_actions}'",
    content
)
# skupper-console: tgz が plugin-proxy-server に無い (integrity が 'sha512-' のまま) 間は触らない (404 で RHDH が起動しなくなる)
if hash_skupper_console not in ('', 'sha512-'):
    content = re.sub(
        r"(internal-plugin-skupper-console[^\n]*\n)\s*disabled:\s*true",
        lambda m: m.group(1) + "        disabled: false",
        content
    )
    content = re.sub(
        r"(internal-plugin-skupper-console[^\n]*\n(?:[^\n]*\n){0,3}?\s*integrity:)\s*'[^']*'",
        lambda m: m.group(1) + f" '{hash_skupper_console}'",
        content
    )

with open(yaml_file, "w") as f:
    f.write(content)
print("Updated integrity hashes in", yaml_file)
PYEOF

    # クラスター上の ConfigMap を更新
    oc apply -f "$dynamic_plugins_yaml" -n "$RHDH_NAMESPACE"

    oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE"

    echo -e "${GREEN}update-plugin 完了。RHDH の起動をお待ちください。${RESET}"
}

# =============================================================================
# update-plugin-21: RHDH 2.1 用のプラグイン再ビルド・反映
#
# update-plugin は 1.10 前提 (rhdh-hub-custom:latest をビルドし、無印の
# dynamic-plugins-rhdh.yaml を更新・適用する)。2.1 の本番に使うと、同名 ConfigMap が
# 1.10 版で上書きされ、OIDC プロバイダーのモジュールが無効になってログインできなくなる
# (docs/rhdh-2.1-cutover.md 参照)。このコマンドは 2.1 版だけを対象にする。
#   1. Node 24 でローカルビルド + 各プラグインを plugin export (2.1 形式)
#   2. customimage-21 で rhdh-hub-custom:2.1 をビルド
#   3. plugin-proxy-server を再起動して tgz を作り直す
#   4. 配信される tgz から integrity を再計算
#   5. openshift/dynamic-plugins-rhdh-2.1.yaml の integrity を更新
#   6. その ConfigMap を適用して RHDH を再起動
# 注意: test-report の scalprum バンドル内ドメイン表の置換 (patch-test-report-domains.py) は
#       1.10 形式 (dist-scalprum) 専用のため、2.1 形式では行わない。
# =============================================================================
update_plugin_21() {
    oc project "$RHDH_NAMESPACE"

    local plugins_yaml="$REPO_ROOT/openshift/dynamic-plugins-rhdh-2.1.yaml"
    local dh_dir
    dh_dir="$(cd "$REPO_ROOT/../developerhub-skeleton/developerhub" 2>/dev/null && pwd)" || {
        echo -e "${RED}エラー: developerhub-skeleton/developerhub が見つかりません${RESET}" >&2
        exit 1
    }
    [ -f "$plugins_yaml" ] || { echo -e "${RED}エラー: $plugins_yaml がありません${RESET}" >&2; exit 1; }

    local plugins="test-report data-catalog menu-links kafka-topic-request-scaffolder-actions skupper-console coding-spec-field"

    echo -e "${BLUE}[1/6] プラグインをローカルでビルド中 (Node 24)...${RESET}"
    _local_build_21 "$dh_dir" $plugins || { echo -e "${RED}ローカルビルドに失敗しました${RESET}" >&2; exit 1; }
    echo -e "${GREEN}  → ビルド完了${RESET}"

    echo -e "${BLUE}[2/6] rhdh-hub-custom:2.1 をビルド中 (customimage-21)...${RESET}"
    customimage_21 || { echo -e "${RED}イメージのビルドに失敗しました${RESET}" >&2; exit 1; }

    echo -e "${BLUE}[3/6] plugin-proxy-server を適用・再起動して tgz を再生成中...${RESET}"
    oc apply -f "$REPO_ROOT/openshift/plugin-server.yaml" -n "$RHDH_NAMESPACE"
    oc rollout restart deployment/plugin-proxy-server -n "$RHDH_NAMESPACE"
    oc rollout status deployment/plugin-proxy-server -n "$RHDH_NAMESPACE" --timeout=180s
    echo -e "${BLUE}[4/6][5/6] 配信される tgz から integrity を計算して $(basename "$plugins_yaml") を更新中...${RESET}"
    _update_integrity_21 "$plugins_yaml" skip-missing $plugins || exit 1

    echo -e "${BLUE}[6/6] ConfigMap を適用して RHDH を再起動中...${RESET}"
    oc apply -f "$plugins_yaml" -n "$RHDH_NAMESPACE"
    oc rollout restart deployment/backstage-developer-hub -n "$RHDH_NAMESPACE"
    oc rollout status deployment/backstage-developer-hub -n "$RHDH_NAMESPACE" --timeout=600s

    echo -e "${GREEN}update-plugin-21 完了。${RESET}"
    echo -e "${YELLOW}ブラウザは強制再読み込み (Cmd+Shift+R) してください。integrity の差分はコミットしてください:${RESET}"
    echo "  git diff --stat openshift/dynamic-plugins-rhdh-2.1.yaml"
}

cleanup() {

    echo -e "${BLUE}クリーンナップ開始...${RESET}"

    ## 共通タスクの削除（ファイル名を deploy と統一: k8-plugin-sa.yaml）
    oc delete -f "$REPO_ROOT/openshift/developer-hub.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found
    oc delete -f "$REPO_ROOT/openshift/app-config-rhdh.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found
    oc delete -f "$REPO_ROOT/openshift/secrets-rhdh.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found
    oc delete -f "$REPO_ROOT/openshift/dynamic-plugins-rhdh.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found
    oc delete -f "$REPO_ROOT/openshift/catalog-info.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found
    oc delete -f "$REPO_ROOT/openshift/k8-plugin-sa.yaml" -n "$RHDH_NAMESPACE" --ignore-not-found

    ## プロジェクトの削除
    oc delete project "$RHDH_NAMESPACE" --ignore-not-found

    echo -e "${GREEN}クリーンナップ完了${RESET}"
}

# =============================================================================
# Step 3: ディスパッチ
# =============================================================================

case "$1" in
    setup)            setup             ;;
    deploy)           deploy            ;;
    restore)          restore_data      ;;
    keycloak)         keycloak          ;;
    pipeline)         pipeline "$@"     ;;
    regithubtoken)    regithubtoken     ;;
    customimage)      customimage       ;;
    customimage-21)   customimage_21    ;;
    resetcustombuild) resetcustombuild  ;;
    update-plugin)    update_plugin     ;;
    update-plugin-21) update_plugin_21  ;;
    target-token)     target_token "$@" ;;
    system-token)     system_token      ;;
    cleanup)          cleanup           ;;
esac
