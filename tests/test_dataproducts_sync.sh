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
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
