#!/usr/bin/env bash
# 1 クラスタ構成で、Maven のキャッシュ PVC をアプリごとに分ける処理 (_split_maven_cache) を試す。クラスタには接続しない。
#   使い方: ./tests/test_split_maven_cache.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
eval "$(sed -n '/^_split_maven_cache() {/,/^}/p' "$ROOT/script/ocpdeploy.sh")"
CICD_NAMESPACE=cicd
in='kind: PipelineRun
spec:
  workspaces:
    - name: maven-cache
      persistentVolumeClaim:
        claimName: maven-cache-pvc'
has() { grep -q -- "$1" <<<"$out"; }
lacks() { ! has "$1"; }
TOPOLOGY=single; out="$(_split_maven_cache web <<<"$in")"
check "single: PipelineRun は、アプリごとの PVC を使う" has 'claimName: maven-cache-web-pvc'
check "single: 共有の PVC を使わない" lacks 'claimName: maven-cache-pvc'
check "single: アプリごとの PVC を作る" has '  name: maven-cache-web-pvc'
check "single: CI/CD の Namespace に作る" has '  namespace: cicd'
out="$(_split_maven_cache web <<<'kind: Pipeline')"
check "single: キャッシュを使わない manifest は、変えない" test "$out" = 'kind: Pipeline'
TOPOLOGY=multi; out="$(_split_maven_cache web <<<"$in")"
check "multi: 変えない" test "$out" = "$in"
check "適用する 2 か所で呼んでいる" test "$(grep -c '_split_maven_cache "\$app" | _pin_pvc_zone' "$ROOT/script/ocpdeploy.sh")" = 2
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
