#!/usr/bin/env bash
# dataproducts-sync.sh を、偽の oc で確かめる
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; W=$(mktemp -d); ok=0; ng=0
check() { if "${@:2}"; then echo "  OK   $1"; ok=$((ok+1)); else echo "  NG   $1"; ng=$((ng+1)); fi; }
DP="$W/dp"; mkdir -p "$W/bin" "$DP/sites/bsite/x" "$DP/dataproduct/dataproduct-x/flink"
echo "      - ORDER_EVENTS_REGISTRY_URL=http://old" > "$DP/sites/bsite/x/kustomization.yaml"
echo "SET 'pipeline.name' = 'x/job';" > "$DP/dataproduct/dataproduct-x/flink/a.sql"
cat > "$W/bin/oc" <<'OC'
#!/usr/bin/env bash
echo "$*" >> "$W/log"
case "$*" in
  *"exec deploy/dataproducts-flink"*)
    names=""; [ -f "$W/synced" ] && names="$AFTER"; names="${names:-$BEFORE}"
    python3 -c 'import json,sys; print(json.dumps({"jobs":[{"name":n,"state":"RUNNING"} for n in sys.argv[1:]]}))' $names ;;
  *"get ingresses"*) echo apps.new.example ;;
  *"sync.status"*) echo "$SYNC" ;;
  *"operationState.phase"*) echo Succeeded ;;
  *initiatedBy*) touch "$W/synced"; echo patched ;;
  *"patch application"*) echo "patched $PATCH" ;;
esac
OC
chmod +x "$W/bin/oc"
run() { command rm -f "$W/log" "$W/synced"; W="$W" PATH="$W/bin:$PATH" DATAPRODUCTS_DIR="$DP" DRONESHOP_STATE_DIR="$W" SYNC_REFRESH_WAIT=0 SYNC_INTERVAL=0 SYNC_SETTLE=0 SYNC_TRIES=2 SYNC_RECHECK=0 \
  BEFORE="${BEFORE:-}" AFTER="${AFTER:-}" SYNC="${SYNC:-OutOfSync}" PATCH="${PATCH:-}" "$ROOT/script/dataproducts-sync.sh" B > "$W/out" 2>&1; }
AFTER="x/job" run; rc=$?
check "Sync して、ジョブが動けば成功" test $rc = 0
check "A の Registry の URL を渡す" grep -q 'droneshop-apicurioregistry-kafkasql.quarkusdroneshop-demo.router-default.apps.new.example' "$W/log"
AFTER="" run; check "ジョブが動かなければ失敗" test $? != 0
BEFORE="x/job" SYNC=Synced PATCH="(no change)" run; rc=$?
check "反映済みなら Sync しない" bash -c "[ $rc = 0 ] && ! grep -q initiatedBy '$W/log'"
BEFORE="old-unnamed" run; rc=$?
check "知らないジョブがあれば Sync しない" bash -c "[ $rc != 0 ] && ! grep -q initiatedBy '$W/log'"
check "restore は鍵を戻してから DB を戻す" grep -q 'lk_key_restore "$s" && pg_restore_dump' "$ROOT/script/restore-from-backup.sh"
check "automation から呼ぶ" grep -q 'dataproducts-sync.sh" "$letter"' "$ROOT/script/automation.sh"
check "restore は MinIO のパスワードも戻す" grep -q 'lk_restart "$s" && minio_cred_restore "$s"' "$ROOT/script/restore-from-backup.sh"
# 確認の後回し: Sync では待たずに記録し、recheck でまとめて確かめる
export SYNC_RECHECK_FILE="$W/record"
AFTER="x/job" run; rc=$?
check "後回し: Sync は待たずに成功し、記録する" bash -c "[ $rc = 0 ] && grep -q 'まとめて行います' '$W/out' && grep -qE '^[0-9]+[|]B[|].*[|]x$' '$W/record'"
unset SYNC_RECHECK_FILE
recheck() { W="$W" PATH="$W/bin:$PATH" DATAPRODUCTS_DIR="$DP" DRONESHOP_STATE_DIR="$W" SYNC_RECHECK=0 BEFORE="" AFTER="x/job" "$ROOT/script/dataproducts-sync.sh" recheck "$W/record" > "$W/out" 2>&1; }
command cp -f "$W/record" "$W/record.keep"
recheck; rc=$?
check "recheck: ジョブが動いていれば成功し、記録を消す" bash -c "[ $rc = 0 ] && grep -q 'B datamesh-x: OK' '$W/out' && [ ! -e '$W/record' ]"
command cp -f "$W/record.keep" "$W/record"; command rm -f "$W/synced"; recheck; rc=$?
check "recheck: 止まっていれば失敗する" bash -c "[ $rc != 0 ] && grep -q 'ジョブが止まりました' '$W/out'"
recheck; check "recheck: 記録が無ければ何もしない" test $? = 0
# droneshop.sh: 最後のサイトの後にだけ確認する
fn="$(sed -n '/^automation_site() {/,/^}/p' "$ROOT/droneshop.sh")"
calls="$( STATE_DIR="$W"; SCRIPTS=S; DRY_RUN=0; warn() { :; }; selected_sites() { echo "A B C DH"; }; in_site() { shift; echo "$*"; }; eval "$fn"; automation_site A; automation_site B; automation_site C )"
check "確認は 1 回だけ、C の後" bash -c '[ "$(grep -c " recheck " <<<"$1")" = 1 ] && [[ "$(tail -1 <<<"$1")" == *" recheck "* ]]' _ "$calls"
mkdir -p "$DP/sites/bsite/y" "$DP/dataproduct/dataproduct-y/flink"; echo "resources: []" > "$DP/sites/bsite/y/kustomization.yaml"
echo "SET 'pipeline.name' = 'y/job';" > "$DP/dataproduct/dataproduct-y/flink/a.sql"
AFTER="y/job" run; rc=$?
check "1 つ失敗しても、次のプロダクトを Sync し、全体は失敗" bash -c "[ $rc != 0 ] && grep -q 'datamesh-y: 起動しました' '$W/out'"
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
