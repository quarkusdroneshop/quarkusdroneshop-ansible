#!/bin/bash
# 同じ名前の Flink ジョブが動いていれば、投入しない (oc は偽物)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
for f in _flink_active_jobs _sql_job_running; do eval "$(awk -v f="$f" 'index($0,f"()")==1{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/ocpdeploy.sh")"; done
ok=0; ng=0
check() { if eval "$2"; then ok=$((ok+1)); echo "OK: $1"; else ng=$((ng+1)); echo "NG: $1"; fi; }
export NAMESPACE=ns FLINK_READ_INTERVAL=0 FLINK_READ_TRIES=2
printf "SET 'pipeline.name' = 'a/one';\nINSERT INTO x SELECT 1;\n-- SET 'pipeline.name' = 'a/comment';\n" > "$W/a.sql"
oc() { echo '{"jobs":[{"name":"a/one","state":"RUNNING"},{"name":"a/old","state":"FAILED"}]}'; }
j="$(_flink_active_jobs)"
check "動いている名前だけを読む" '[ "$j" = a/one ]'
check "動いていれば、投入しない" '_sql_job_running "$W/a.sql" "$j"'
check "動いていなければ、投入する" '! _sql_job_running "$W/a.sql" a/other'
check "ジョブが無ければ、投入する" '! _sql_job_running "$W/a.sql" ""'
check "コメントの名前は見ない" '! _sql_job_running "$W/a.sql" a/comment'
oc() { return 1; }
( _flink_active_jobs >/dev/null ); check "読めなければ失敗" '[ $? = 1 ]'
echo "結果: ${ok} OK / ${ng} NG"; [ "$ng" = 0 ]
