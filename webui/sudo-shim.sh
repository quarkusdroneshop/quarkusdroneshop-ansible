#!/bin/sh
# sudo の代用: 権限を上げずに、コマンドをそのまま実行する (コンテナの中の、platform ステージ用)
while [ $# -gt 0 ]; do
    case "$1" in
        -H|-S|-n|-E|-s|-k|-b|--preserve-env) shift ;;
        -u|-g|-p|-C|-h|-r|-t|-U) shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) break ;;
    esac
done
exec "$@"
