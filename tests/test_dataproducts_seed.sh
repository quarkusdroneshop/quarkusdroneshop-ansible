#!/usr/bin/env bash
# dataproducts-seed.sh: 空のサイトはバックアップから戻し、足りないテーブルを作る。状態の確認 (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
has() { grep -q -- "$1" <<<"$o"; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/dp/sites/asite/p" "$W/dp/dataproduct/dataproduct-p/iceberg" "$W/dp/dataproduct/dataproduct-p/flink" "$W/backup/A"
cat > "$W/dp/dataproduct/dataproduct-p/iceberg/t.sql" <<'S'
CREATE SCHEMA IF NOT EXISTS iceberg.dataproducts;
-- コメント, (括弧)
CREATE TABLE IF NOT EXISTS iceberg.dataproducts.t1 (id VARCHAR, price DECIMAL(10, 2), at TIMESTAMP(3))
WITH (format = 'PARQUET', partitioning = ARRAY['day(at)', 'id']);
CREATE TABLE IF NOT EXISTS iceberg.dataproducts.t2 (id VARCHAR) WITH (format = 'PARQUET');
ALTER TABLE iceberg.dataproducts.t2 ADD COLUMN IF NOT EXISTS tags ARRAY(VARCHAR);
S
echo "SET 'pipeline.name' = 'p/j';" > "$W/dp/dataproduct/dataproduct-p/flink/j.sql"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
url="${!#}"; a="$*"; a="${a%\?snapshots=refs}"
case "$a" in *"| gzip -c"*) exec > >(gzip -c) ;; esac
case "$a" in
  *jobs/overview*) echo '{"jobs":[{"name":"p/j","state":"'"${JOB_STATE:-RUNNING}"'"}]}' ;;
  *v1/config*) printf '{"defaults":{"prefix":"wh"}}\n200\n' ;;
  *POST*dataproducts/tables) cat >> "$FAKE/posted"; echo >> "$FAKE/posted"; printf '{}\n200\n' ;;
  *POST*tables/t*) cat >> "$FAKE/commits"; printf '{}\n200\n' ;;
  *tables/t*) f='{"id":1,"name":"id","required":false,"type":"string"}'
    case "$a" in *tables/t1) f="$f,"'{"id":2,"name":"price","type":"string"},{"id":3,"name":"at","type":"timestamp"}' ;; esac
    printf '{"metadata":{"table-uuid":"u","current-schema-id":0,"last-column-id":3,"schemas":[{"type":"struct","schema-id":0,"fields":[%s]}]}}\n200\n' "$f" ;;
  *POST*namespaces*) cat >/dev/null; printf '{}\n409\n' ;;
  *namespaces/dataproducts/tables*)
    if [ -f "$FAKE/restored" ]; then printf '{"identifiers":[{"name":"t1"}]}\n200\n'
    else printf '{"identifiers":[%s]}\n200\n' "${TABLES:-}"; fi ;;
esac
S
cat > "$W/bin/restore" <<'S'
#!/bin/bash
echo "$* SYNC=$SYNC_DATAPRODUCTS KC=$KUBECONFIG_A" >> "$FAKE/restore-args"
[ "${RESTORE_FAIL:-}" = 1 ] && exit 1
touch "$FAKE/restored"
S
chmod +x "$W/bin/"*
run() { rm -f "$W/commits" "$W/posted" "$W/restored" "$W/restore-args"; o="$(env PATH="$W/bin:$PATH" FAKE="$W" KUBECONFIG=/kc DATAPRODUCTS_DIR="$W/dp" BACKUP_DIR="$W/backup" RESTORE_SCRIPT="$W/bin/restore" LK_TRIES=1 "$@" "$ROOT/script/dataproducts-seed.sh" ${MODE:-} A 2>&1)"; rc=$?; }
posted() { python3 -c 'import json,sys; print(" ".join(json.loads(l)["name"] for l in open(sys.argv[1]) if l.strip()))' "$W/posted" 2>/dev/null; }

run
check "バックアップが無ければ、空のテーブルを作る" test "$rc:$(posted)" = "0:t1 t2"
check "型と区切りを変換する" python3 -c 'import json,sys
t=json.loads(open(sys.argv[1]).readline())
assert [f["type"] for f in t["schema"]["fields"]]==["string","decimal(10,2)","timestamp"]
assert [(p["name"],p["source-id"],p["transform"]) for p in t["partition-spec"]["fields"]]==[("at_day",3,"day"),("id",1,"identity")]' "$W/posted"
: > "$W/backup/A/lakekeeper-pg-all.sql.gz"; : > "$W/backup/A/minio-export.tar.gz"
run
check "空でバックアップがあれば、戻してから、足りない分だけ作る" test "$rc:$(posted)" = "0:t2"
check "戻すときは、そのサイトだけ、Sync なしで" grep -qx -- "--apply --yes --only minio,lakekeeper --sites A SYNC=0 KC=/kc" "$W/restore-args"
run TABLES='{"name":"t2"}'
check "テーブルがあるサイトは、戻さない" test ! -e "$W/restore-args" -a "$(posted)" = t1
run RESTORE_DATA=n
check "RESTORE_DATA=n なら、戻さない" test ! -e "$W/restore-args" -a "$(posted)" = "t1 t2"
run RESTORE_FAIL=1
check "戻せなければ、空のテーブルを作らない" test "$rc" = 1 -a ! -e "$W/posted"
MODE=check run TABLES='{"name":"t1"}' JOB_STATE=FAILED
check "check: テーブルの有無と、ジョブの状態" test "$o" = $'table t1 ok\ntable t2 ng\njob p/j ng'
check "check は何も変えない" test ! -e "$W/posted" -a ! -e "$W/restore-args"
run TABLES='{"name":"t2"}'
check "足りない列を足す (list の要素にも ID)" python3 -c 'import json,sys
c=json.load(open(sys.argv[1])); s=c["updates"][0]
assert [f["name"] for f in s["schema"]["fields"]]==["id","tags"]
assert s["schema"]["fields"][1]["id"]==4 and s["schema"]["fields"][1]["type"]["element-id"]==5 and s["last-column-id"]==5' "$W/commits"
MODE=check run TABLES='{"name":"t2"}'
check "check: 足りない列を出す" has "column t2.tags ng"
# 実際の定義が、すべて読めること
dp="${REAL_DP:-$ROOT/../datamesh-dataproducts}"
if [ -d "$dp/dataproduct" ]; then
    n="$(python3 -I "$ROOT/script/lib/iceberg_tables.py" "$dp"/dataproduct/*/iceberg/*.sql | wc -l | tr -d ' ')"
    m="$(cat "$dp"/dataproduct/*/iceberg/*.sql | grep -c '^CREATE TABLE')"
    check "実際の定義 ($m 個) を、すべて読める" test "$n" = "$m"
fi
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
