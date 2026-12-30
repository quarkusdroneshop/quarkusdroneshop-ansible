#!/usr/bin/env bash
# 1 クラスタ構成 (TOPOLOGY=single) で並行するステージと、DH の Operator をまとめて入れる設定を確かめる。
#   使い方: ./tests/test_single_parallel.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
# droneshop.sh の並行実行の設定の部分だけを、指定の環境で評価する
conf() { env -i "$@" bash --norc -c 'eval "$(sed -n "/^: \"\${PARALLEL:=0}\"/,/^: \"\${ENABLE_AIAGENT/p" "$1" | sed "\$d")"; echo "$PARALLEL|$PARALLEL_STAGES|$PARALLEL_FIRST_STAGES"' _ "$ROOT/droneshop.sh"; }
check "single でも PARALLEL=1 が効き、platform と cicd だけ" test "$(conf TOPOLOGY=single PARALLEL=1)" = "1|platform cicd|platform cicd"
check "single で PARALLEL を指定しなければ、順番" test "$(conf TOPOLOGY=single | cut -d'|' -f1)" = 0
check "SINGLE_PARALLEL_STAGES を空にすると、並行しない" test "$(conf TOPOLOGY=single PARALLEL=1 SINGLE_PARALLEL_STAGES= | cut -d'|' -f2)" = ""
check "multi は、これまでどおり" test "$(conf PARALLEL=1 | cut -d'|' -f3)" = platform
check "DH の Operator は、まとめて適用してから待つ" grep -q "operator_batch: \"{{ site in \['A', 'B', 'C', 'DH'\] }}\"" "$ROOT/playbooks/operators.yml"
check "Runner の見積もりは、single を順番として数える" grep -q '_setting(conf, "TOPOLOGY") == "single"' "$ROOT/webui/estimate.py"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
