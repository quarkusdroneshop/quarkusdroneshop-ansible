#!/usr/bin/env bash
# droneshop.sh repos: 無いリポジトリだけを clone する (手元の file:// を使う。ネットワークは使わない)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
OK=0; NG=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  OK   $1"; OK=$((OK+1)); else echo "  NG   $1"; NG=$((NG+1)); fi; }

git init -q "$T/src" && git -C "$T/src" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
: > "$T/clusters.env"
for n in TEKTON_PIPELINES DATAMESH_DATAPRODUCTS DEVELOPERHUB_SKELETON DATAMESH_AI_AGENT_PLATFORM DATAMESH_CONSOLE DATAMESH_GANGIPERFORMANCESUITE DATAMESH_YATASECURITYINSIGHT; do
    echo "REPO_URL_$n=file://$T/src" >> "$T/clusters.env"
done
mkdir -p "$T/ws/datamesh-console" && echo keep > "$T/ws/datamesh-console/mine.txt"
run() { REPOS_DIR="$T/ws" DRONESHOP_STATE_DIR="$T/state" CLUSTER_GUARD_DIR="$T/state" bash "$ROOT/droneshop.sh" repos --config "$T/clusters.env" "$@" </dev/null 2>&1; }

out="$(run -n)"
check "dry-run は、無いものを示すだけ" '[[ "$out" == *"✗ tekton-pipelines"* ]] && [ ! -e "$T/ws/tekton-pipelines" ]'
out="$(run)"
check "端末でなく --yes も無いときは、clone しない" '[ ! -e "$T/ws/tekton-pipelines" ]'
out="$(run -y)"; rc=$?
check "--yes で、無いものを clone する" '[ $rc = 0 ] && [ -d "$T/ws/tekton-pipelines/.git" ] && [ -d "$T/ws/datamesh-gangiperformancesuite/.git" ]'
check "すでにあるフォルダには触らない" '[ -f "$T/ws/datamesh-console/mine.txt" ] && [ ! -e "$T/ws/datamesh-console/.git" ]'
out="$(run -y)"
check "2 回目は、何もしない" '[[ "$out" == *"すべて揃っています"* ]]'
rm -rf "$T/ws/tekton-pipelines" "$T/ws/developerhub-skeleton"
echo "REPO_URL_TEKTON_PIPELINES=file://$T/nothing" >> "$T/clusters.env"
out="$(run -y)"; rc=$?
check "失敗しても残りは clone し、失敗を示して 1 で終わる" '[ $rc != 0 ] && [ -d "$T/ws/developerhub-skeleton/.git" ] && [[ "$out" == *"clone できなかったもの: tekton-pipelines"* ]]'

echo "結果: $OK 件 OK / $NG 件 NG"
[ "$NG" = 0 ]
