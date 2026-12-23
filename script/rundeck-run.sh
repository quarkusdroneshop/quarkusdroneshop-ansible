#!/usr/bin/env bash
# script/rundeck-run.sh — Rundeck のジョブから、droneshop.sh up を呼ぶ。
# Rundeck のコマンドは、引用符や $(...) を、うまく扱えない (FROM="login": command not found になる)。
# そのため、ジョブは、引用符の無い --キー=値 だけを渡し、組み立ては、ここで行う。
#   --mode=dry-run|実行   --only=ステージ[,…]   --from=ステージ   --skip=ステージ[,…]   (値が空なら、無いものとして扱う)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mode="dry-run"; only=""; from=""; skip=""
for a in "$@"; do
    case "$a" in
        --mode=*) mode="${a#--mode=}" ;;
        --only=*) only="${a#--only=}" ;;
        --from=*) from="${a#--from=}" ;;
        --skip=*) skip="${a#--skip=}" ;;
        *) echo "不明な引数: $a" >&2; exit 2 ;;
    esac
done
args=(up)
[ "$mode" = "dry-run" ] && args+=(--dry-run)
[ -n "$only" ] && args+=(--only "$only")
[ -n "$from" ] && args+=(--from "$from")
[ -n "$skip" ] && args+=(--skip "$skip")
echo "+ ./droneshop.sh ${args[*]}"
cd "$ROOT" && exec ./droneshop.sh "${args[@]}"
