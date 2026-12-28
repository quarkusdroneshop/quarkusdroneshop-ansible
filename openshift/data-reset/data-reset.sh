#!/usr/bin/env bash
# =============================================================================
# デモのデータを初期化する (A・B・C)。元に戻せない。
#
#   DRY_RUN=true (既定)  何をするかを表示する (読むだけ)
#   DRY_RUN=false        実行する
#
# 順番: アプリと複製を止める → Flink のジョブを止める → Kafka の中身を消す → DB を消す
#       → Iceberg の表を空にする → 起動して、Flink のジョブを投入し直す (ArgoCD の Sync)
# 途中で失敗したら、直してから、もう一度実行する (何度実行してもよい)。
#
# 接続先: K8S_API_URL_A/B/C、K8S_TOKEN_A/B/C、K8S_CA_A/B/C
# =============================================================================
set -euo pipefail

NS="${DEMO_NAMESPACE:-${DEMO_NS:-quarkusdroneshop-demo}}"
ARGO_NS="${ARGO_NAMESPACE:-openshift-gitops}"
DRY_RUN="${DRY_RUN:-true}"
SITES="A B C"

apps_A="web counter";                                             apps_B="factory inventory production-control qdca10 qdca10pro"
apps_C="homeoffice-backend"
# DB ごとの、消す表。マスタ (storelocation、app_settings) は残す
tables_A="droneshop.factory_event droneshop.factory_line droneshop.factory_order droneshop.factory_outbox droneshop.lineitems droneshop.orders droneshop.outboxevent"
tables_B="droneshop.inventory droneshop.productmaster droneshop.parts_stock droneshop.lineitems droneshop.orders droneshop.outboxevent droneshop.processed_events"
tables_C="droneshop.averageorderuptime droneshop.itemsales droneshop.lineitems droneshop.orders droneshop.outboxevent droneshop.productitemsales droneshop.productsales droneshop.qdca10lineitem droneshop.qdca10prolineitem droneshop.storeserversales"

log() { echo "$(date -u +%H:%M:%S) $*"; }
die() { echo "NG $*" >&2; exit 1; }

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

oc_at() { # <サイト> <namespace> <oc の引数...>
    local site="$1" ns="$2" url token ca; shift 2
    url="K8S_API_URL_$site"; token="K8S_TOKEN_$site"; ca="K8S_CA_$site"
    printf '%s\n' "${!ca}" > "$work/ca-$site"
    oc --server="${!url}" --token="${!token}" --certificate-authority="$work/ca-$site" -n "$ns" "$@"
}
oc_site() { local site="$1"; shift; oc_at "$site" "$NS" "$@"; }
apps() { local v="apps_$1"; echo "${!v}"; }
pod() { oc_site "$1" get pod -l "$2" -o name | head -1; }
broker() { pod "$1" strimzi.io/broker-role=true; }
flink() { oc_site "$1" get pod -o name | grep -E '^pod/dataproducts-flink-[a-z0-9]+-[a-z0-9]+$' | head -1; }
in_broker() { local site="$1"; shift; oc_site "$site" exec -i "$(broker "$site")" -- "$@"; }
in_db() { local site="$1" db="$2"; shift 2
    oc_site "$site" exec -i "$(pod "$site" postgres-operator.crunchydata.com/role=master)" -c database -- psql -v ON_ERROR_STOP=1 -d "$db" "$@"; }
in_flink() { local site="$1"; shift; oc_site "$site" exec "$(flink "$site")" -c flink-main-container -- "$@"; }
data_apps() { oc_at "$1" "$ARGO_NS" get applications.argoproj.io -o name | grep '/datamesh-' || true; }

# 内部用と、スキーマのレジストリのトピックは残す
data_topics() {
    in_broker "$1" bin/kafka-topics.sh --bootstrap-server localhost:9092 --list |
        grep -vE '^__|^kafkasql-|^registry-events$|^mm2-offset-syncs\.|(mirrormaker2|mm2-|connect).*-(configs|offsets|status)$|heartbeats|checkpoints\.internal'
}

precheck() {
    local site v app
    for site in $SITES; do
        for v in "K8S_API_URL_$site" "K8S_TOKEN_$site" "K8S_CA_$site"; do
            [ -n "${!v:-}" ] || die "$v がありません"
        done
        for app in $(apps "$site"); do
            oc_site "$site" get deploy "$app" -o name >/dev/null || die "$site: Deployment $app が読めません"
        done
        [ -n "$(broker "$site")" ] || die "$site: Kafka のブローカーがありません"
        [ -n "$(flink "$site")" ] || die "$site: Flink がありません"
        [ -n "$(pod "$site" postgres-operator.crunchydata.com/role=master)" ] || die "$site: DB がありません"
        for app in $(data_apps "$site"); do
            v="$(oc_at "$site" "$ARGO_NS" get "$app" -o jsonpath='{.status.sync.status}')"
            # Sync で投入し直すので、差分があると、別の変更まで反映してしまう
            [ "$v" = Synced ] || die "$site: $app が $v です。先に Sync の状態を直してください"
        done
    done
}

plan() {
    local site
    for site in $SITES; do
        log "== $site"
        log "  止めるアプリ: $(apps "$site")"
        log "  Kafka のトピック: $(data_topics "$site" | wc -l | tr -d ' ') 個の中身を消す"
        log "  Flink を投入し直す: $(data_apps "$site" | sed 's|.*/||' | tr '\n' ' ')"
        local t="tables_$site"; log "  DB の表を空にする: ${!t}"
    done
    log "  B の productiondb は、表を作り直して、初期値に戻す"
}

stop_apps() {
    local site="$1" app n r
    for app in $(apps "$site"); do
        n="$(oc_site "$site" get deploy "$app" -o jsonpath='{.spec.replicas}')"
        # 前回の失敗で 0 のままなら、記録してある数を残す
        [ "$n" = 0 ] || oc_site "$site" annotate deploy "$app" --overwrite "data-reset/replicas=$n" >/dev/null
        oc_site "$site" scale deploy "$app" --replicas=0 >/dev/null
    done
    for r in $(oc_site "$site" get kafkamirrormaker2 -o name); do
        n="$(oc_site "$site" get "$r" -o jsonpath='{.spec.replicas}')"
        [ "$n" = 0 ] || oc_site "$site" annotate "$r" --overwrite "data-reset/replicas=${n:-1}" >/dev/null
        oc_site "$site" patch "$r" --type=merge -p '{"spec":{"replicas":0}}' >/dev/null
    done
    for r in $(oc_site "$site" get kafkaconnector -o name); do
        oc_site "$site" patch "$r" --type=merge -p '{"spec":{"state":"stopped"}}' >/dev/null
    done
    for app in $(apps "$site"); do
        oc_site "$site" rollout status deploy "$app" --timeout=180s >/dev/null
    done
}

start_apps() {
    local site="$1" app n r
    for r in $(oc_site "$site" get kafkaconnector -o name); do
        oc_site "$site" patch "$r" --type=merge -p '{"spec":{"state":"running"}}' >/dev/null
    done
    for r in $(oc_site "$site" get kafkamirrormaker2 -o name); do
        n="$(oc_site "$site" get "$r" -o jsonpath='{.metadata.annotations.data-reset/replicas}')"
        oc_site "$site" patch "$r" --type=merge -p "{\"spec\":{\"replicas\":${n:-1}}}" >/dev/null
    done
    for app in $(apps "$site"); do
        n="$(oc_site "$site" get deploy "$app" -o jsonpath='{.metadata.annotations.data-reset/replicas}')"
        oc_site "$site" scale deploy "$app" --replicas="${n:-1}" >/dev/null
    done
}

cancel_flink() {
    local site="$1" ids id
    ids="$(in_flink "$site" curl -sf localhost:8081/jobs | grep -oE '\{"id":"[0-9a-f]+","status":"(RUNNING|RESTARTING|CREATED|FAILING)"' | grep -oE '[0-9a-f]{32}' || true)"
    for id in $ids; do
        in_flink "$site" curl -sf -X PATCH "localhost:8081/jobs/$id?mode=cancel" >/dev/null
    done
    log "  $site: Flink のジョブ $(echo "$ids" | grep -c . || true) 本を停止"
}

clear_kafka() {
    local site="$1" topic json compact
    for topic in $(data_topics "$site"); do
        compact=""
        # 圧縮 (compact) のトピックは、そのままでは消せないので、一時的に delete にする
        if in_broker "$site" bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic "$topic" </dev/null |
            head -1 | grep -qE 'cleanup\.policy=compact(,|$|[[:space:]])'; then
            compact=1
            in_broker "$site" bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --topic "$topic" \
                --add-config cleanup.policy=delete </dev/null >/dev/null
        fi
        json="$(in_broker "$site" bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic "$topic" </dev/null |
            grep -oE 'Partition: [0-9]+' | awk -v t="$topic" '{printf "%s{\"topic\":\"%s\",\"partition\":%s,\"offset\":-1}", (NR>1?",":""), t, $2}')"
        printf '{"version":1,"partitions":[%s]}' "$json" |
            in_broker "$site" sh -c 'cat > /tmp/reset.json && bin/kafka-delete-records.sh --bootstrap-server localhost:9092 --offset-json-file /tmp/reset.json' >/dev/null
        if [ -n "$compact" ]; then
            in_broker "$site" bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --topic "$topic" \
                --add-config cleanup.policy=compact </dev/null >/dev/null
        fi
    done
    log "  $site: Kafka の中身を削除"
}

clear_db() {
    local site="$1" t="tables_$1" list="" table
    for table in ${!t}; do
        [ "$(in_db "$site" droneshopdb -At -c "select to_regclass('$table') is not null" </dev/null)" = t ] && list="$list${list:+, }$table"
    done
    [ -z "$list" ] || in_db "$site" droneshopdb -c "TRUNCATE $list CASCADE" </dev/null >/dev/null
    if [ "$site" = B ]; then
        # 生産管理は、起動時に Flyway が表と初期値を作り直す
        in_db B productiondb <<'SQL' >/dev/null
DO $$ DECLARE r record; BEGIN
  FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
    EXECUTE format('DROP TABLE IF EXISTS public.%I CASCADE', r.tablename);
  END LOOP;
  FOR r IN SELECT sequencename FROM pg_sequences WHERE schemaname = 'public' LOOP
    EXECUTE format('DROP SEQUENCE IF EXISTS public.%I CASCADE', r.sequencename);
  END LOOP;
END $$;
SQL
    fi
    log "  $site: DB を削除"
}

# Iceberg は、表の定義を残して、現在のスナップショットの参照を外す (中身が空になる)
clear_iceberg() {
    local site="$1" base prefix table count=0
    base="http://dataproducts-lakekeeper:8181/catalog/v1"
    prefix="$(in_flink "$site" curl -sf "$base/config?warehouse=dataproducts" | grep -oE '"prefix":"[^"]+"' | head -1 | cut -d'"' -f4)"
    [ -n "$prefix" ] || die "$site: Iceberg のカタログが読めません"
    for table in $(in_flink "$site" curl -sf "$base/$prefix/namespaces/dataproducts/tables" | grep -oE '"name":"[^"]+"' | cut -d'"' -f4); do
        in_flink "$site" curl -sf "$base/$prefix/namespaces/dataproducts/tables/$table" | grep -q '"current-snapshot-id":[0-9]' || continue
        in_flink "$site" curl -sf -X POST -H 'Content-Type: application/json' "$base/$prefix/namespaces/dataproducts/tables/$table" \
            -d '{"requirements":[],"updates":[{"action":"remove-snapshot-ref","ref-name":"main"}]}' >/dev/null ||
            die "$site: $table を空にできませんでした"
        count=$((count + 1))
    done
    log "  $site: Iceberg の表 $count 個を空にした"
}

# データプロダクトの Sync のフックが、スキーマの登録と、Flink のジョブの投入をする
submit_flink() {
    local site="$1" app phase
    for app in $(data_apps "$site"); do
        oc_at "$site" "$ARGO_NS" patch "$app" --type=merge -p '{"operation":{"initiatedBy":{"username":"data-reset"},"sync":{}}}' >/dev/null
        phase=""
        for _ in $(seq 1 120); do
            sleep "${POLL_SECONDS:-5}"
            phase="$(oc_at "$site" "$ARGO_NS" get "$app" -o jsonpath='{.status.operationState.phase}')"
            case "$phase" in Succeeded) break ;; Failed|Error) die "$site: $app の Sync が失敗しました" ;; esac
        done
        [ "$phase" = Succeeded ] || die "$site: $app の Sync が終わりません"
        log "  $site: ${app##*/} を投入"
    done
}

main() {
    precheck
    plan
    if [ "$DRY_RUN" != false ]; then log "DRY_RUN なので、何も変えていません"; return 0; fi
    log "停止";           for s in $SITES; do stop_apps "$s"; done
    log "Flink";          for s in $SITES; do cancel_flink "$s"; done
    log "Kafka";          for s in $SITES; do clear_kafka "$s"; done
    log "DB";             for s in $SITES; do clear_db "$s"; done
    log "Iceberg";        for s in $SITES; do clear_iceberg "$s"; done
    log "起動";           for s in $SITES; do start_apps "$s"; done
    log "Flink の投入";   for s in $SITES; do submit_flink "$s"; done
    log "完了"
}
main "$@"
