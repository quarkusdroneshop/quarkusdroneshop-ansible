#!/bin/bash
# =============================================================================
# Script Name: openmetadata.sh
# Description: This script deploys OpenMetadata to OpenShift.
# Author: Noriaki Mushino
# Date Created: 2026-06-24
# Last Modified: 2026-07-18
# Version: 1.1
#
# Usage:
#   ./script/openmetadata.sh deploy    - Deploy OpenMetadata and its dependencies.
#   ./script/openmetadata.sh cleanup   - Uninstall OpenMetadata.
#
# Prerequisites:
#   - OpenShift CLI (oc) is installed and configured
#   - helm is installed
#   - User is logged into OpenShift
#
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# 非対話実行用ヘルパー (ASSUME_YES=1 等で read をスキップ)
source "${SCRIPT_DIR}/lib/noninteractive.sh"
source "${SCRIPT_DIR}/lib/backup-dir.sh"
OPENMETADATASPACE="openmetadata"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"

usage() {
    echo -e "${YELLOW}使用方法:${RESET}"
    echo "  $0 deploy                 OpenMetadata と依存関係をデプロイ"
    echo "  $0 restore                openmetadata-export の mysql_dump を復元 (旧形式。通常は restore-from-backup.sh)"
    echo "  $0 cleanup                OpenMetadata をアンインストール"
}

# =============================================================================
# Step 1: コマンド検証（無効なら即終了）
# =============================================================================

case "${1:-}" in
    deploy|restore|cleanup) ;;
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

deploy() {
    echo -e "${BLUE}セットアップ開始...${RESET}"

    # プロジェクトの作成
    oc delete project "$OPENMETADATASPACE" --ignore-not-found=true || true
    oc new-project "$OPENMETADATASPACE"

    # シークレットの作成
    # (airflow-secrets / airflow-mysql-secrets は Airflow 無効化に伴い不要になったため作成しない)
    oc create secret generic mysql-secrets \
        --from-literal=openmetadata-mysql-password=openmetadata_password \
        -n "$OPENMETADATASPACE"

    # 既存 SA への SCC 付与（プロジェクト作成直後）
    for sa in builder default deployer mysql openmetadata; do
        oc adm policy add-scc-to-user anyuid -z "$sa" -n "$OPENMETADATASPACE"
    done

    # OpenMetadata 依存 Pod のインストール
    # Airflow は values-openmetadata-dependencies.yaml で無効化している。
    # openmetadata本体 (values-openmetadata.yaml) の pipelineServiceClientConfig.type: "k8s"
    # により、メタデータ収集パイプラインの実行は OpenShift ネイティブの Job に任せる設計のため、
    # Airflow自体はOpenMetadataの動作に不要（バージョンによりOpenShift上で不安定になることがある）
    echo -e "${BLUE}[1/2] openmetadata-dependencies (MySQL / OpenSearch) をインストール中...${RESET}"
    helm repo add open-metadata https://helm.open-metadata.org 2>/dev/null || true
    helm repo update
    # バージョンは固定せず、プロビジョニング時点の最新チャートを選ぶ。
    # 固定したい場合は OPENMETADATA_VERSION=2.1.1 のように環境変数で指定する。
    local om_chart_version om_app_version
    om_chart_version="${OPENMETADATA_VERSION:-$(helm search repo open-metadata/openmetadata --output json \
        | jq -r '[.[] | select(.name=="open-metadata/openmetadata")][0].version')}"
    om_app_version="$(helm search repo open-metadata/openmetadata --version "$om_chart_version" --output json \
        | jq -r '[.[] | select(.name=="open-metadata/openmetadata")][0].app_version')"
    if [ -z "$om_chart_version" ] || [ "$om_chart_version" = "null" ]; then
        echo -e "${RED}OpenMetadata の Helm チャートのバージョンを取得できませんでした${RESET}" >&2
        exit 1
    fi
    echo -e "${BLUE}OpenMetadata チャート ${om_chart_version} (アプリ ${om_app_version}) を使用します${RESET}"

    helm install openmetadata-dependencies open-metadata/openmetadata-dependencies \
        --version "$om_chart_version" \
        -n "$OPENMETADATASPACE" \
        -f "$REPO_ROOT/openshift/values-openmetadata-dependencies.yaml"

    # OpenMetadata 本体のインストール
    echo -e "${BLUE}[2/2] openmetadata をインストール中...${RESET}"
    helm install openmetadata open-metadata/openmetadata \
        --version "$om_chart_version" \
        --set image.tag="$om_app_version" \
        -n "$OPENMETADATASPACE" \
        -f "$REPO_ROOT/openshift/values-openmetadata.yaml"
    oc expose svc openmetadata -n "$OPENMETADATASPACE"
    # TLS 無しの Route は https:// で「Application is not available」(503) になるため edge で終端する
    oc patch route openmetadata -n "$OPENMETADATASPACE" --type=merge \
        -p '{"spec":{"tls":{"termination":"edge","insecureEdgeTerminationPolicy":"Redirect"}}}'

    # このステージは namespace ごと作り直すため、先に作られていた RHDH 連携用の
    # om-proxy (rhdh-deploy が適用) も消える。ここで再適用する。
    local apps_domain
    apps_domain="$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
    sed "s|{{ ocp_apps_domain }}|${apps_domain}|g" "$REPO_ROOT/openshift/om-proxy.yaml" | oc apply -f -

    _auto_restore

    echo -e "${GREEN}OpenMetadata のデプロイが完了しました。${RESET}"
    echo -e "${YELLOW}Pod の起動には数分かかります: oc get pod -n ${OPENMETADATASPACE} -w${RESET}"
}

# deploy は namespace ごと作り直すので、DB は毎回空になる。バックアップがあれば、そのまま戻す (RESTORE_DATA=n で省略)。
# 暗号鍵 (fernet) の Secret を先に戻さないと、DB の接続情報を復号できないため、om-secrets,om を使う。失敗しても deploy は成功のまま
_auto_restore() {
    local dir="${BACKUP_DIR:-$(latest_backup_dir "$REPO_ROOT/../backup-dh-export")}" script="${RESTORE_SCRIPT:-$SCRIPT_DIR/restore-from-backup.sh}"
    local retry="  ./script/restore-from-backup.sh --only om-secrets,om --apply"
    [ -f "$dir/openmetadata/mysql-all.sql.gz" ] || { echo "OpenMetadata のバックアップがないため、空のまま使います"; return 0; }
    if [ "${RESTORE_DATA:-y}" = n ]; then
        echo "RESTORE_DATA=n のため、OpenMetadata のデータは戻しません。戻すには:"; echo "$retry"
        return 0
    fi
    echo "OpenMetadata のデータをバックアップから戻します (起動を待ちます)"
    # 初回の起動 (DB の移行) が終わる前に戻すと、移行と流し込みがぶつかる
    if oc rollout status deployment/openmetadata -n "$OPENMETADATASPACE" --timeout="${OM_ROLLOUT_TIMEOUT:-900s}" \
            && KUBECONFIG_DH="${KUBECONFIG:-$HOME/.kube/config}" \
                "$script" --apply --yes --only om-secrets,om --sites "" --backup "$dir" </dev/null; then
        return 0
    fi
    echo -e "${YELLOW}警告: OpenMetadata のデータを戻せませんでした。配備は完了しています。次で、やり直せます:${RESET}" >&2
    echo "$retry" >&2
}

# -----------------------------------------------------------------------------
# openmetadata-export の最新 mysql_dump_*.sql (ファイル名のタイムスタンプが最大のもの) を
# 新しい OpenMetadata の MySQL (openmetadata_db) へ復元する。
#   OPENMETADATA_EXPORT_DIR  : ダンプのあるディレクトリ (既定: <repo>/../openmetadata-export)
#   OPENMETADATA_DUMP        : 復元するダンプを明示 (既定: 最新)
# 復元後は openmetadata を再起動する (run-db-migrations が新バージョンのスキーマへ更新する)。
# 検索インデックスは空になるため、可能なら reindex も実行する。
# -----------------------------------------------------------------------------
restore_data() {
    local dir dump pw_cmd
    dir="${OPENMETADATA_EXPORT_DIR:-$REPO_ROOT/../openmetadata-export}"
    dump="${OPENMETADATA_DUMP:-$(ls -1 "$dir"/mysql_dump_*.sql 2>/dev/null | sort | tail -1)}"
    if [ -z "$dump" ] || [ ! -f "$dump" ]; then
        echo -e "${YELLOW}復元するダンプが見つかりません (${dir}/mysql_dump_*.sql)。スキップします。${RESET}"
        return 0
    fi
    echo -e "${BLUE}OpenMetadata データ復元: $(basename "$dump") ($(du -h "$dump" | cut -f1))${RESET}"

    # MySQL と OpenMetadata 本体 (初期スキーマ作成) の起動を待つ
    # (Pod 名はチャート版で mysql-0 / mysql-84-0 のように変わるため、名前で探す)
    local mysql_pod="" k=0
    until [ -n "$mysql_pod" ]; do
        mysql_pod="$(oc get pod -n "$OPENMETADATASPACE" -o name 2>/dev/null | sed 's|pod/||' | grep -E '^mysql(-[0-9]+)?-0$' | head -1)"
        [ -n "$mysql_pod" ] && break
        [ "$k" -ge 60 ] && { echo -e "${RED}MySQL Pod が見つかりません${RESET}" >&2; return 1; }
        sleep 5; k=$((k+1))
    done
    oc wait --for=condition=Ready "pod/$mysql_pod" -n "$OPENMETADATASPACE" --timeout=600s
    local i=0
    until oc get deployment openmetadata -n "$OPENMETADATASPACE" &>/dev/null; do
        [ "$i" -ge 60 ] && { echo -e "${RED}openmetadata Deployment が作成されません${RESET}" >&2; return 1; }
        sleep 5; i=$((i+1))
    done
    oc rollout status deployment/openmetadata -n "$OPENMETADATASPACE" --timeout=600s || true

    # 書き込み競合を避けるため本体を止めてから復元する
    oc scale deployment/openmetadata -n "$OPENMETADATASPACE" --replicas=0
    oc wait --for=delete pod -l app.kubernetes.io/name=openmetadata -n "$OPENMETADATASPACE" --timeout=120s 2>/dev/null || true

    # 旧ダンプ (MySQL 8.0 / OM 1.x) は utf8mb3 / utf8mb4_unicode_ci のテーブルを含む。
    # 新しい OpenMetadata (2.x) のマイグレーションは utf8mb4_0900_ai_ci のテーブルから外部キーを
    # 張るため、照合順序が混在すると "Cannot add foreign key constraint" で起動に失敗する。
    # 復元前にダンプ内の文字セット/照合順序を新既定 (utf8mb4_0900_ai_ci) に揃える。
    local fixed
    fixed="$(mktemp -t om_restore.XXXXXX)"
    LC_ALL=C sed -E 's/utf8mb3_general_ci/utf8mb4_0900_ai_ci/g; s/utf8mb3_bin/utf8mb4_bin/g; s/utf8mb3/utf8mb4/g; s/utf8mb4_unicode_ci/utf8mb4_0900_ai_ci/g' "$dump" > "$fixed"

    # 大容量ストリームの oc exec はタイムアウトしやすいため、Pod 内に置いてから流し込む
    oc cp "$fixed" "$OPENMETADATASPACE/$mysql_pod:/tmp/om_restore.sql" -c mysql
    rm -f "$fixed"
    # DB を作り直してから読み込む (途中まで進んだマイグレーションの残骸を残さないため)。
    # 以降の起動時に run-db-migrations が新バージョンのスキーマへ更新する。
    oc exec -n "$OPENMETADATASPACE" "$mysql_pod" -c mysql -- bash -c \
        'PW="$(cat "$MYSQL_ROOT_PASSWORD_FILE")"
         mysql -uroot -p"$PW" -e "DROP DATABASE IF EXISTS openmetadata_db; CREATE DATABASE openmetadata_db CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci" 2>/dev/null
         mysql -uroot -p"$PW" -e "GRANT ALL ON openmetadata_db.* TO \"openmetadata_user\"@\"%\"" 2>/dev/null || true
         mysql --force -uroot -p"$PW" openmetadata_db < /tmp/om_restore.sql 2>/tmp/om_restore.err
         grep -v Warning /tmp/om_restore.err | head -10
         rm -f /tmp/om_restore.sql /tmp/om_restore.err; exit 0'

    # Trino の ingestion パイプライン (metadata / profiler / autoClassification) に、システムスキーマの
    # 除外フィルタを入れる。ダンプにはフィルタが無く、information_schema.* まで対象になって
    # プロファイラーが "No profile data computed for ...information_schema.applicable_roles" で失敗するため。
    # (スキーマ名に対するフィルタ。データベース欄ではなく schemaFilterPattern に入れる)
    # OpenMetadata を止めている間に DB (ingestion_pipeline_entity) を直接更新するので認証は不要。
    echo -e "${BLUE}Trino パイプラインにシステムスキーマの除外フィルタを設定中...${RESET}"
    oc exec -n "$OPENMETADATASPACE" "$mysql_pod" -c mysql -- bash -c \
        'mysql -uroot -p"$(cat "$MYSQL_ROOT_PASSWORD_FILE")" openmetadata_db 2>&1 -e "
UPDATE ingestion_pipeline_entity
   SET json = JSON_SET(json, \"$.sourceConfig.config.schemaFilterPattern\",
         JSON_OBJECT(\"includes\", JSON_ARRAY(\".*\"),
                     \"excludes\", JSON_ARRAY(\"^information_schema$\", \"^system$\", \"^runtime$\", \"^metadata$\")))
 WHERE name LIKE \"%trino%\"
   AND JSON_UNQUOTE(JSON_EXTRACT(json, \"$.pipelineType\")) IN (\"metadata\", \"profiler\", \"autoClassification\");
SELECT ROW_COUNT() AS updated_pipelines;" | grep -v Warning' || true

    oc scale deployment/openmetadata -n "$OPENMETADATASPACE" --replicas=1
    oc rollout status deployment/openmetadata -n "$OPENMETADATASPACE" --timeout=600s

    # 検索インデックス (OpenSearch) を再構築 (ベストエフォート)
    echo -e "${BLUE}検索インデックスを再構築中...${RESET}"
    oc exec -n "$OPENMETADATASPACE" deploy/openmetadata -- \
        /opt/openmetadata/bootstrap/openmetadata-ops.sh reindex 2>&1 | tail -3 \
        || echo -e "${YELLOW}reindex を自動実行できませんでした。UI の Settings > Applications > SearchIndexingApplication から実行してください。${RESET}"

    echo -e "${GREEN}OpenMetadata データ復元が完了しました ($(basename "$dump"))${RESET}"
}

cleanup() {
    echo -e "${BLUE}クリーンアップ開始...${RESET}"
    helm uninstall openmetadata -n "$OPENMETADATASPACE" 2>/dev/null || true
    helm uninstall openmetadata-dependencies -n "$OPENMETADATASPACE" 2>/dev/null || true

    _ask_yes DELETE_CONFREM "本当にプロジェクトを削除してもよろしいですか？(yes/no): "
    if [ "$DELETE_CONFREM" = "yes" ]; then
        oc delete project "$OPENMETADATASPACE" --force --grace-period=0 2>/dev/null || true
        echo -e "${GREEN}プロジェクト ${OPENMETADATASPACE} を削除しました。${RESET}"
    else
        echo -e "${YELLOW}プロジェクトの削除をスキップしました。${RESET}"
    fi
}

# =============================================================================
# Step 3: ディスパッチ
# =============================================================================

case "$1" in
    deploy)  deploy  ;;
    restore) restore_data ;;
    cleanup) cleanup ;;
esac
