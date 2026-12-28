#!/usr/bin/env bash
# =============================================================================
# データプロダクトの Sync の前に、書き込み先の Iceberg テーブルをそろえる。
#   ./dataproducts-seed.sh A|B|C         (KUBECONFIG は、そのサイトのもの)
#   ./dataproducts-seed.sh check A|B|C   テーブルとジョブの状態を出す (読み取りだけ。"table|job 名前 ok|ng")
# - テーブルが 1 つも無く、バックアップがあれば、MinIO と Lakekeeper を戻す (RESTORE_DATA=n で戻さない)。
#   テーブルが 1 つでもあるサイトは、戻さない (いまのデータを上書きしない)。
# - そのあと、足りないテーブルを、定義から空で作る (あるものは変えない)。
# - 戻すのに失敗したときは、空のテーブルを作らない (作ると、次の実行で、戻さなくなる)。
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/lib/backup-dir.sh"
DP="${DATAPRODUCTS_DIR:-$ROOT/../datamesh-dataproducts}"
BACKUP_DIR="${BACKUP_DIR:-$(latest_backup_dir "$ROOT/../backup-dh-export")}"
RESTORE="${RESTORE_SCRIPT:-$SCRIPT_DIR/restore-from-backup.sh}"
NS="${DEMO_NS:-quarkusdroneshop-demo}"
LK="${LAKEKEEPER_URL:-http://dataproducts-lakekeeper:8181/catalog}"
warn() { echo "  ⚠ $*" >&2; }

mode=seed
[ "${1:-}" = check ] && { mode=check; shift; }
letter="${1:-}"
case "$letter" in A|B|C) ;; *) echo "使い方: $0 [check] A|B|C" >&2; exit 2 ;; esac
site="$(printf '%s' "$letter" | tr 'A-C' 'a-c')site"

products=""
for d in "$DP/sites/$site"/*/; do [ -d "$d" ] && products="$products $(basename "$d")"; done
[ -n "$products" ] || exit 0
ddl=(); jobs=""
for p in $products; do
    for f in "$DP/dataproduct/dataproduct-$p"/iceberg/*.sql; do [ -f "$f" ] && ddl+=("$f"); done
    jobs="$jobs
$(cat "$DP/dataproduct/dataproduct-$p"/flink/*.sql 2>/dev/null | grep -v '^[[:space:]]*--' \
        | sed -nE "s/.*'pipeline\.name'[[:space:]]*=[[:space:]]*'([^']+)'.*/\1/p")"
done
[ "${#ddl[@]}" -gt 0 ] || exit 0

# -i は、本文を送るときだけ付ける。標準入力が空の -i は、大きい応答が途中で切れる
flink_pod() { oc -n "$NS" exec deploy/dataproducts-flink -c flink-main-container -- "$@"; }
flink_send() { oc -n "$NS" exec -i deploy/dataproducts-flink -c flink-main-container -- "$@"; }
# lk <method> <path> [body]  → 1 行目から本文、最後の行が HTTP の番号
lk() {
    if [ "$1" = GET ]; then flink_pod curl -s -m 30 -w '\n%{http_code}' "$LK$2"
    else printf '%s' "$3" | flink_send curl -s -m 30 -w '\n%{http_code}' -X "$1" -H 'Content-Type: application/json' -d @- "$LK$2"; fi
}
code_of() { printf '%s\n' "$1" | tail -1; }
body_of() { printf '%s\n' "$1" | sed '$d'; }

prefix=""
open_catalog() {
    local out i
    for i in $(seq 1 "${LK_TRIES:-30}"); do
        out="$(lk GET "/v1/config?warehouse=dataproducts" 2>/dev/null)"
        [ "$(code_of "$out")" = 200 ] && break
        [ "$mode" = check ] && return 1
        sleep "${LK_INTERVAL:-10}"
    done
    [ "$(code_of "$out")" = 200 ] || return 1
    prefix="$(body_of "$out" | python3 -I -c 'import json,sys
d=json.load(sys.stdin); print({**d.get("defaults",{}),**d.get("overrides",{})}.get("prefix",""))')" || return 1
    [ -n "$prefix" ]
}
# テーブルの名前 (1 行に 1 つ)。名前空間が無ければ、空。読めなければ失敗
list_tables() {
    local out
    out="$(lk GET "/v1/$prefix/namespaces/dataproducts/tables")" || return 1
    case "$(code_of "$out")" in
        404) return 0 ;;
        200) body_of "$out" | python3 -I -c 'import json,sys
[print(t["name"]) for t in json.load(sys.stdin)["identifiers"]]' ;;
        *) return 1 ;;
    esac
}
TOOL="$SCRIPT_DIR/lib/iceberg_tables.py"
# 足りない列の名前。読めなければ失敗
load_table() {
    # 応答は、数百 KB〜数 MB になり、oc exec の出力が途中で切れる。Pod の中で圧縮して受け取る
    local out
    out="$(flink_pod sh -c 'curl -s -m 60 -w "\n%{http_code}" "$1" | gzip -c' sh "$LK/v1/$prefix/namespaces/dataproducts/tables/$1?snapshots=refs" | gzip -dc)" || return 1
    [ "$(code_of "$out")" = 200 ] && body_of "$out"
}
defs="$(python3 -I "$SCRIPT_DIR/lib/iceberg_tables.py" "${ddl[@]}")" || { warn "テーブル定義を読めません"; exit 1; }
name_of() { printf '%s' "$1" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["name"])'; }

if [ "$mode" = check ]; then
    if open_catalog && have="$(list_tables)"; then
        while IFS= read -r def; do
            n="$(name_of "$def")"
            if ! printf '%s\n' "$have" | grep -qxF -- "$n"; then echo "table $n ng"; continue; fi
            if cols="$(load_table "$n" | python3 -I "$TOOL" --missing "$def")"; then
                echo "table $n ok"
                for c in $cols; do echo "column $n.$c ng"; done
            else
                echo "table $n(読めない) ng"
            fi
        done <<<"$defs"
    else
        echo "table (Lakekeeper を読めない) ng"
    fi
    if running="$(flink_pod curl -sf -m 30 localhost:8081/jobs/overview | python3 -I -c 'import json,sys
[print(j["name"]) for j in json.load(sys.stdin)["jobs"] if j["state"]=="RUNNING"]')"; then
        for n in $jobs; do
            if printf '%s\n' "$running" | grep -qxF -- "$n"; then echo "job $n ok"; else echo "job $n ng"; fi
        done
    else
        echo "job (Flink を読めない) ng"
    fi
    exit 0
fi

open_catalog || { warn "Lakekeeper に接続できないので、テーブルをそろえられません"; exit 1; }
have="$(list_tables)" || { warn "Lakekeeper のテーブルを読めないので、何もしません"; exit 1; }

if [ -z "$have" ] && [ "${RESTORE_DATA:-y}" != n ] \
    && [ -r "$BACKUP_DIR/$letter/lakekeeper-pg-all.sql.gz" ] && [ -r "$BACKUP_DIR/$letter/minio-export.tar.gz" ]; then
    echo "  サイト $letter にはテーブルが無いので、バックアップから MinIO と Lakekeeper を戻します"
    env "KUBECONFIG_$letter=${KUBECONFIG:?KUBECONFIG が必要です}" SYNC_DATAPRODUCTS=0 BACKUP_DIR="$BACKUP_DIR" \
        "$RESTORE" --apply --yes --only minio,lakekeeper --sites "$letter" \
        || { warn "復元に失敗しました。空のテーブルは作りません"; exit 1; }
    open_catalog && have="$(list_tables)" || { warn "復元のあと、Lakekeeper を読めません"; exit 1; }
fi

out="$(lk POST "/v1/$prefix/namespaces" '{"namespace":["dataproducts"]}')"
case "$(code_of "$out")" in 200|409) ;; *) warn "名前空間 dataproducts を作れません (HTTP $(code_of "$out"))"; exit 1 ;; esac
failed=0; made=0
while IFS= read -r def; do
    n="$(name_of "$def")"
    if printf '%s\n' "$have" | grep -qxF -- "$n"; then
        commit="$(load_table "$n" | python3 -I "$TOOL" --commit "$def")" || { warn "テーブル $n を読めません"; failed=1; continue; }
        [ -n "$commit" ] || continue
        out="$(lk POST "/v1/$prefix/namespaces/dataproducts/tables/$n" "$commit")"
        case "$(code_of "$out")" in
            200) echo "  列を追加しました: $n"; made=$((made+1)) ;;
            *) warn "テーブル $n に列を追加できません (HTTP $(code_of "$out"))"; failed=1 ;;
        esac
        continue
    fi
    out="$(lk POST "/v1/$prefix/namespaces/dataproducts/tables" "$def")"
    case "$(code_of "$out")" in
        200) echo "  テーブルを作りました: $n"; made=$((made+1)) ;;
        409) ;;
        *) warn "テーブル $n を作れません (HTTP $(code_of "$out"))"; failed=1 ;;
    esac
done <<<"$defs"
[ "$made" = 0 ] && [ "$failed" = 0 ] && echo "  サイト $letter のテーブルは、そろっています"
exit "$failed"
