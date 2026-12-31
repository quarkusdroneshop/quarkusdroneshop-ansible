#!/usr/bin/env bash
# 1 クラスタ構成で、同じ PipelineRun の Pod を同じノードに置く指定 (_colocate_pipeline_run) を試す。クラスタには接続しない。
#   使い方: ./tests/test_colocate_pipeline.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
eval "$(sed -n '/^_colocate_pipeline_run() {/,/^}/p' "$ROOT/script/ocpdeploy.sh")"
in='kind: Pipeline
metadata:
  name: p
spec:
  tasks: []
---
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  name: run-x
  labels:
    app: x
spec:
  pipelineRef:
    name: p'
TOPOLOGY=single; out="$(_colocate_pipeline_run <<<"$in")"
check "single: PipelineRun に 1 回だけ足す" test "$(grep -c 'taskRunTemplate:' <<<"$out")" = 1
check "single: 自分の名前の Pod と同じノード" grep -q 'tekton.dev/pipelineRun: run-x$' <<<"$out"
check "single: Pipeline は変えない" test "$(sed -n '/^---/q;p' <<<"$out")" = "$(sed -n '/^---/q;p' <<<"$in")"
check "single: 指定があれば、足さない" test "$(_colocate_pipeline_run <<<"$out")" = "$out"
TOPOLOGY=multi; check "multi: 変えない" test "$(_colocate_pipeline_run <<<"$in")" = "$in"
check "適用する 2 か所で呼んでいる" test "$(grep -c '| _colocate_pipeline_run |' "$ROOT/script/ocpdeploy.sh")" = 2
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
