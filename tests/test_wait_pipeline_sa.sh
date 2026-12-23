#!/usr/bin/env bash
# pipeline SA があれば進み、無ければ待ってから失敗する (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin"; sed -n '/^_wait_pipeline_sa() {/,/^}/p' "$ROOT/script/ocpdeploy.sh" > "$W/f.sh"
# 3 回目から SA がある
printf '#!/bin/sh\necho x >> "%s/n"; [ $(wc -l < "%s/n") -ge ${FROM:-1} ]\n' "$W" "$W" > "$W/bin/oc"; chmod +x "$W/bin/oc"
w() { command rm -f "$W/n"; FROM=$1 PIPELINE_SA_TRIES=4 PIPELINE_SA_INTERVAL=0 PATH="$W/bin:$PATH" bash -c 'set -euo pipefail; . "$1"; CICD_NAMESPACE=c; RED=; YELLOW=; RESET=; _wait_pipeline_sa' _ "$W/f.sh" >/dev/null 2>&1; }
check "後からできれば成功する" w 3
w 99; r=$?
check "できなければ失敗する" [ $r != 0 ]
check "PipelineRun を作る前に呼んでいる" bash -c "[ \$(grep -n '_wait_pipeline_sa || return 1' '$ROOT/script/ocpdeploy.sh' | cut -d: -f1) -lt \$(grep -n '_pipeline_apply_app \"\$app\"' '$ROOT/script/ocpdeploy.sh' | cut -d: -f1) ]"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
