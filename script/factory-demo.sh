#!/usr/bin/env bash
# 工場デモで増えたものを、クラスタごとに用意する。既定は試行で、--apply を付けると実行する。
# 接続先は今の KUBECONFIG。--site で、そのクラスタの役割を指定する (A: DC、B: バックオフィス、F: 工場)。
#
#   ./script/factory-demo.sh platform --site F            工場クラスタの Kafka とスキーマレジストリ
#   ./script/factory-demo.sh link     --site F|B|A        サイト間の接続と、他サイトのレジストリの URL (F → B → A の順)
#   ./script/factory-demo.sh prepare  --site A|B|F|C      トピック、そのクラスタで発行するスキーマ、Secret、DB (C はトピックだけ)
#   ./script/factory-demo.sh db       --site B            production-control の DB と Secret だけ (cicd の前に使う)
#   ./script/factory-demo.sh enable   --site B|A          qdca10 と qdca10pro をファサードにする (B)、工場連携を有効にする (A)。B → A の順
#
# F クラスタがない間は、factory (模擬工場) を B に置き、そのデータを工場のデータとする (FACTORY_SITE=B が既定)。
# F を使うときは FACTORY_SITE=F。アプリの配備は Tekton と Argo CD (droneshop.sh の cicd) で行う。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE="$(cd "$ROOT/.." && pwd)"
NS="${NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/demo-ns.sh"
APPLY=false
ARGS=()
SITE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) APPLY=true ;;
        --site)  SITE="$(echo "${2:-}" | tr '[:lower:]' '[:upper:]')"; shift ;;
        *)       ARGS+=("$1") ;;
    esac
    shift
done
CMD="${ARGS[0]:-}"

run() {
    echo "+ $*"
    if $APPLY; then "$@"; fi
}

confirm() {
    $APPLY || { echo "(試行です。実行するには --apply を付けます)"; return 0; }
    echo "接続先: $(oc whoami --show-server)  namespace: $NS"
    [ "${ASSUME_YES:-0}" = 1 ] && return 0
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

# クラスタごとの、スキーマの発行元 (受ける側は、発行元のレジストリを読む)
subjects() {
    local factory="response-factory-job dataproduct-process-progress dataproduct-equipment-status dataproduct-warehouse-stock"
    case "$SITE" in
        A) echo "request-production-order dataproduct-order-tracking" ;;
        B) echo "response-production-order request-work-order response-work-order request-factory-job" \
                "request-parts-consume dataproduct-parts-stock dataproduct-production-plan" \
                "request-parts-restock request-inventory-restock request-restock-order response-restock-order" \
                "dataproduct-production-result dataproduct-delivery-estimate dataproduct-parts-catalog"
           if [ "$FACTORY_SITE" = B ]; then echo "$factory"; fi ;;
        F) echo "$factory" ;;
    esac
}

schemas() {
    local dir name file
    dir="$(mktemp -d)"
    for name in $(subjects); do
        file="$(find "$WORKSPACE"/quarkusdroneshop-{production-control,factory,inventory,counter,qdca10}/src/main/resources/avro -name "$name.avsc" | head -1)"
        [ -n "$file" ] || { echo "スキーマがありません: $name" >&2; return 1; }
        cp -f "$file" "$dir/"
    done
    echo "+ スキーマ $(ls "$dir" | wc -l | tr -d ' ') 件を、このクラスタのレジストリに登録"
    if $APPLY; then
        local script="$WORKSPACE/datamesh-dataproducts/release/base/scripts"
        if [ "$SITE" = F ]; then
            # 工場クラスタには Keycloak がないので、認証なしで登録する
            local url; url="http://$(oc get route -n "$NS" -o name -o jsonpath='{.items[*].spec.host}' | tr ' ' '\n' | grep -i apicurio | head -1)"
            PYTHONPATH="$script" python3 -c 'import sys, pathlib, register_schemas as r
bad = [f.name for f in sorted(pathlib.Path(sys.argv[2]).glob("*.avsc")) if r.register(sys.argv[1], "", r.subject_for(f), f.read_text())[0] != 200]
sys.exit("登録に失敗: " + ", ".join(bad) if bad else 0)' "$url" "$dir"
        else
            local key
            for key in KEYCLOAK_TOKEN_URL REGISTRY_CLIENT_ID REGISTRY_CLIENT_SECRET APICURIO_REGISTRY_URL; do
                if [ -z "${!key:-}" ]; then
                    export "$key=$(oc get secret dataproducts-flink-auth -n "$NS" -o "jsonpath={.data.$key}" | base64 -d)"
                fi
            done
            python3 "$script/register_schemas.py" "$dir"
        fi
    fi
    rm -rf "$dir"
}

platform() {
    [ "$SITE" = F ] || { echo "platform は --site F だけです" >&2; exit 1; }
    confirm
    run ansible-playbook "$ROOT/playbooks/operators.yml" -e site=F
    run ansible-playbook "$ROOT/playbooks/factory-platform.yml"
}

# 他サイトのレジストリの URL を droneshop-config に入れる (値は環境変数で渡す。無いキーは変えない)
registry_urls() {
    local key data=""
    for key in DC_REGISTRY_URL FACTORY_REGISTRY_URL BACKOFFICE_REGISTRY_URL; do
        if [ -n "${!key:-}" ]; then data="$data${data:+,}\"$key\":\"${!key}\""; fi
    done
    [ -z "$data" ] || run oc patch configmap droneshop-config -n "$NS" --type=merge -p "{\"data\":{$data}}"
}

link() {
    local dir="$ROOT/openshift/factory-demo"
    confirm
    case "$SITE" in
        F) run env SKUPPER_SITE=F "$ROOT/script/ocpdeploy.sh" skupper deploy
           run oc apply -f "$(ns_file "$dir/mm2-b-to-factory.yaml")" ;;
        B) if [ "$FACTORY_SITE" = F ]; then
               run skupper token redeem "$ROOT/skupper-token-f.yaml" -n "$NS"
               run skupper listener create external-shop-cluster-kafka-fsite 9094 -n "$NS"
               run oc apply -f "$(ns_file "$dir/mm2-factory-to-b.yaml")"
           fi
           run oc apply -f "$(ns_file "$dir/mm2-a-to-b.yaml")"
           run oc apply -f "$(ns_file "$dir/mm2-c-to-b.yaml")" ;;
        A) run oc apply -f "$(ns_file "$dir/mm2-b-to-a.yaml")" ;;
    esac
    registry_urls
}

prepare() {
    confirm
    # C (バックオフィス) は、書き込む依頼トピックだけ。スキーマは B のレジストリを使う
    if [ "$SITE" = C ]; then
        run oc apply -f "$(ns_file "$ROOT/openshift/factory-demo/kafka-topics-hq.yaml")"
        run oc wait --for=condition=Ready -f "$(ns_file "$ROOT/openshift/factory-demo/kafka-topics-hq.yaml")" --timeout=180s
        return 0
    fi
    run oc apply -f "$(ns_file "$ROOT/openshift/factory-demo/kafka-topics.yaml")"
    run oc wait --for=condition=Ready -f "$(ns_file "$ROOT/openshift/factory-demo/kafka-topics.yaml")" --timeout=180s
    schemas
    if [ "$SITE" = "$FACTORY_SITE" ]; then
        secret factory-admin "token=$(random)"
    fi
    if [ "$SITE" = A ]; then secret web-audience "admin-token=$(random)"; fi
    if [ "$SITE" = B ]; then production_db; fi
}

# 配備済みのアプリだけを再起動する。未配備のアプリは、配備されたときに droneshop-config の値を読む
restart() { # <deployment...>
    local d found=()
    for d in "$@"; do
        if ! $APPLY || oc get deployment "$d" -n "$NS" >/dev/null 2>&1; then found+=("deployment/$d")
        else echo "$d は未配備です。配備されると、有効な状態で起動します"; fi
    done
    [ "${#found[@]}" -eq 0 ] || run oc rollout restart "${found[@]}" -n "$NS"
}

enable() {
    case "$SITE" in
        B)
            echo "qdca10 と qdca10pro を、工場の手前のファサードにします (模擬製造の受注は読み捨てます)。"
            confirm
            run oc patch configmap droneshop-config -n "$NS" --type=merge -p '{"data":{"DRONESHOP_FACADE_ENABLED":"true"}}'
            restart qdca10 qdca10pro
            echo "続けて、A で工場連携を有効にします: enable --site A" ;;
        A)
            echo "前提: 全サイトの prepare と link が済み、アプリが Sync され、B の enable が済んでいること。"
            confirm
            local sql="$WORKSPACE/quarkusdroneshop-counter/src/main/resources/db/factory-integration.sql"
            echo "+ $sql を droneshopdb に適用"
            # 表はアプリのロールで作る。管理者のまま作ると、counter が "permission denied" で読み書きできない
            if $APPLY; then { echo 'set role droneshopadmin;'; cat "$sql"; } | psql_primary droneshopdb; fi
            local host='<web-audience の Route のホスト名>'
            if $APPLY; then
                host="$(oc get route web-audience -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null)" || host=""
                # web が未配備で Route が無いときは、OpenShift が付けるのと同じ名前にする
                if [ -z "$host" ]; then
                    host="$(oc get ingresses.config cluster -o jsonpath='{.spec.domain}')"
                    [ -n "$host" ] || { echo "apps ドメインを取得できません" >&2; exit 1; }
                    host="web-audience-$NS.$host"
                fi
            fi
            run oc patch configmap droneshop-config -n "$NS" --type=merge -p \
                "{\"data\":{\"DRONESHOP_FACTORY_ENABLED\":\"true\",\"DRONESHOP_CONFIGURATOR_ENABLED\":\"true\",\"AUDIENCE_PUBLIC_HOST\":\"$host\",\"AUDIENCE_PUBLIC_URL\":\"https://$host/audience\"}}"
            restart counter web ;;
        *) echo "enable は --site B か A です" >&2; exit 1 ;;
    esac
}

FACTORY_SITE="${FACTORY_SITE:-B}"
case "$SITE" in
    A|B|F) ;;
    C) [ "$CMD" = prepare ] || { echo "--site C は prepare だけです" >&2; exit 1; } ;;
    *) [ -z "$CMD" ] || { echo "--site A|B|F (prepare は C も) を指定します" >&2; exit 1; } ;;
esac
case "$CMD" in
    platform) platform ;;
    link)     link ;;
    prepare)  prepare ;;
    db)       [ "$SITE" = B ] || { echo "db は --site B だけです" >&2; exit 1; }
              confirm; production_db ;;
    enable)   enable ;;
    *) sed -n '2,14p' "$0"; exit 1 ;;
esac
