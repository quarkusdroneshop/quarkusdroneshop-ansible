#!/usr/bin/env bash
# アプリの Pipeline 適用で droneshop-config を上書きしないこと
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; W=$(mktemp -d); ok=0; ng=0
check() { if "${@:2}"; then echo "  OK   $1"; ok=$((ok+1)); else echo "  NG   $1"; ng=$((ng+1)); fi; }
sed -n '/^_drop_droneshop_config() {/,/^}/p' "$ROOT/script/ocpdeploy.sh" > "$W/f.sh"; . "$W/f.sh"
printf '%s\n' 'apiVersion: v1' 'data:' '  A: b' 'kind: ConfigMap' 'metadata:' '  name: droneshop-config' '---' \
  'apiVersion: v1' 'kind: ConfigMap' 'metadata:' '  name: other' '---' \
  'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: droneshop-config' > "$W/in"
_drop_droneshop_config < "$W/in" > "$W/out"
check "droneshop-config の ConfigMap を除く" bash -c "! grep -q 'A: b' '$W/out'"
check "ほかの ConfigMap は残す" grep -q 'name: other' "$W/out"
check "同名の別の種類は残す" grep -q 'kind: Deployment' "$W/out"
check "区切りは 1 つ" test "$(grep -c '^---' "$W/out")" = 1
check "Pipeline の適用は、すべてこれを通す" bash -c "! grep '_pipeline_manifest \"\$app\" | oc' '$ROOT/script/ocpdeploy.sh'"
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
