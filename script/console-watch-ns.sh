#!/usr/bin/env bash
# =============================================================================
# Streams for Apache Kafka Console の Operator が監視する Namespace を設定する
#
#   script/console-watch-ns.sh <namespace,namespace,...>
#
# 監視していない Namespace に Console を作っても、Operator は何も作らない (NamespaceNotWatched)
# =============================================================================
set -euo pipefail
list="${1:-}"
[[ "$list" =~ ^[a-z0-9-]+(,[a-z0-9-]+)*$ ]] || { echo "Namespace の一覧が不正です: $list (カンマ区切り)" >&2; exit 2; }
oc patch subscription amq-streams-console -n openshift-operators --type=merge \
    -p "{\"spec\":{\"config\":{\"env\":[{\"name\":\"CONSOLE_WATCH_NAMESPACES\",\"value\":\"$list\"}]}}}"
