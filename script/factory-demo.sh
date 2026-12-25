#!/usr/bin/env bash
# 工場デモで増えたもの (トピック、スキーマ、Secret、DB、ConfigMap) を用意して、工場連携を有効にする。
# 既定は試行で、実行する内容を表示するだけ。--apply を付けると、確認のうえで実行する。
#
#   ./script/factory-demo.sh prepare [--apply]                        トピック、スキーマ、Secret、DB
#   ./script/factory-demo.sh enable [--apply]                         counter の工場連携を有効にする (最後に実行)
#
# アプリの配備は Tekton と Argo CD で行う (prepare のあと):
#   PIPELINE_APPS="factory production-control" ./script/ocpdeploy.sh pipeline deploy
# このあと Argo CD の画面で、2 つの Application を Sync する。
# 担当者の画面には、Keycloak のクライアント、Secret production-oidc、Route が要る (無い間は、担当者の操作を拒否する)。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
NS="${NAMESPACE:-quarkusdroneshop-demo}"
APPLY=false
ARGS=()
for a in "$@"; do
    if [ "$a" = "--apply" ]; then APPLY=true; else ARGS+=("$a"); fi
done
CMD="${ARGS[0]:-}"

run() {
    echo "+ $*"
    if $APPLY; then "$@"; fi
}

confirm() {
    $APPLY || { echo "(試行です。実行するには --apply を付けます)"; return 0; }
    echo "接続先: $(oc whoami --show-server)  namespace: $NS"
    read -r -p "この接続先を変更します。よければ yes: " answer
    [ "$answer" = "yes" ] || { echo "中止しました"; exit 1; }
}

random() { python3 -c 'import secrets; print(secrets.token_urlsafe(24))'; }

# Secret は無いときだけ作る。値は表示せず、コマンドの引数にも出さない
secret() { # secret <名前> <キー=値>...
    local name="$1"; shift
    if ! $APPLY; then echo "+ Secret $name を作成 (無いときだけ)"; return 0; fi
    if oc get secret "$name" -n "$NS" >/dev/null 2>&1; then echo "Secret $name はあります (変更しません)"; return 0; fi
    printf '%s\n' "$@" | oc create secret generic "$name" -n "$NS" --from-env-file=/dev/stdin
}

psql_primary() { # SQL は標準入力で渡す。psql_primary <データベース>
    local pod
    pod="$(oc get pod -n "$NS" -o name -l postgres-operator.crunchydata.com/cluster=droneshopdb,postgres-operator.crunchydata.com/role=master | head -1)"
    [ -n "$pod" ] || { echo "PostgreSQL の primary が見つかりません" >&2; return 1; }
    oc exec -i -n "$NS" "$pod" -c database -- psql -q -v ON_ERROR_STOP=1 -d "$1"
}

# production-control の DB。PostgresCluster の定義は変えず、ロールとデータベースを足す
production_db() {
    if ! $APPLY; then echo "+ DB productiondb とロール production、Secret production-db を作成 (無いときだけ)"; return 0; fi
    if oc get secret production-db -n "$NS" >/dev/null 2>&1; then echo "Secret production-db はあります (DB は変更しません)"; return 0; fi
    local password; password="$(random)"
    psql_primary postgres <<SQL
SELECT 'CREATE ROLE production LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'production')\gexec
ALTER ROLE production PASSWORD '$password';
SELECT 'CREATE DATABASE productiondb OWNER production' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'productiondb')\gexec
SQL
    secret production-db "url=jdbc:postgresql://droneshopdb-ha:5432/productiondb" user=production "password=$password"
}

# 各アプリの Avro (写しは同じ内容) を集めて、互換性の検査つきの登録スクリプトに渡す
schemas() {
    local dir app
    dir="$(mktemp -d)"
    for app in production-control factory inventory counter; do
        find "$WORKSPACE/quarkusdroneshop-$app/src/main/resources/avro" \( -name 'request-*.avsc' -o -name 'response-*.avsc' -o -name 'dataproduct-*.avsc' \) -exec cp -f {} "$dir/" \;
    done
    echo "+ スキーマ $(ls "$dir" | wc -l | tr -d ' ') 件を Apicurio に登録 (Secret dataproducts-flink-auth を使う)"
    if $APPLY; then
        local key
        for key in KEYCLOAK_TOKEN_URL REGISTRY_CLIENT_ID REGISTRY_CLIENT_SECRET APICURIO_REGISTRY_URL; do
            # 環境変数で指定されていれば、そちらを使う (クラスタ内の URL しか無いときなど)
            if [ -z "${!key:-}" ]; then
                export "$key=$(oc get secret dataproducts-flink-auth -n "$NS" -o "jsonpath={.data.$key}" | base64 -d)"
            fi
        done
        python3 "$WORKSPACE/datamesh-dataproducts/release/base/scripts/register_schemas.py" "$dir"
    fi
    rm -rf "$dir"
}

prepare() {
    confirm
    run oc apply -f "$ROOT/openshift/factory-demo/kafka-topics.yaml"
    run oc wait --for=condition=Ready -f "$ROOT/openshift/factory-demo/kafka-topics.yaml" --timeout=180s
    schemas
    secret factory-admin "token=$(random)"
    secret web-audience "admin-token=$(random)"
    production_db
}

enable() {
    echo "前提: prepare と、factory と production-control の Sync が済み、counter、web、inventory が新しい版で動いていること。"
    echo "qdca10 と qdca10pro を止めます (同じ注文を二重に製造しないため)。"
    confirm
    local sql="$WORKSPACE/quarkusdroneshop-counter/src/main/resources/db/factory-integration.sql"
    echo "+ $sql を droneshopdb に適用"
    if $APPLY; then psql_primary droneshopdb < "$sql"; fi
    run oc scale deployment/qdca10 deployment/qdca10pro -n "$NS" --replicas=0
    local host='<web-audience の Route のホスト名>'
    if $APPLY; then host="$(oc get route web-audience -n "$NS" -o jsonpath='{.spec.host}')"; fi
    run oc patch configmap droneshop-config -n "$NS" --type=merge -p \
        "{\"data\":{\"DRONESHOP_FACTORY_ENABLED\":\"true\",\"DRONESHOP_CONFIGURATOR_ENABLED\":\"true\",\"AUDIENCE_PUBLIC_HOST\":\"$host\",\"AUDIENCE_PUBLIC_URL\":\"https://$host/audience\"}}"
    run oc rollout restart deployment/counter deployment/web -n "$NS"
    echo "戻すとき: DRONESHOP_FACTORY_ENABLED を false にして counter を再起動し、qdca10 と qdca10pro を元の数に戻します。"
}

case "$CMD" in
    prepare) prepare ;;
    enable)  enable ;;
    *) sed -n '2,12p' "$0"; exit 1 ;;
esac
