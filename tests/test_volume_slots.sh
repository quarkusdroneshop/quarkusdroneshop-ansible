#!/usr/bin/env bash
# 1 クラスタ構成の、ボリュームの接続枠の確認 (check_volume_slots) を、偽の oc で試す。クラスターには触らない。
#   使い方: ./tests/test_volume_slots.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
# droneshop.sh から、確認の関数だけを取り出す
eval "$(sed -n '/^volume_slots() {/,/^# preflight: 実行の前に/p' "$ROOT/droneshop.sh")"
warn() { echo "WARN: $*"; }; err() { echo "ERR: $*"; }; ok_() { :; }
TOPOLOGY=single; NODES=1; TAINT=""; FAIL=0
oc_site() {
    [ "$FAIL" = 0 ] || return 1
    python3 -c '
import json, sys
kind, n, taint = sys.argv[1], int(sys.argv[2]), sys.argv[3]
names = ["n%d" % i for i in range(n)]
if kind == "nodes":
    items = [{"metadata": {"name": x}, "spec": {"taints": [{"effect": taint}]} if taint and x == "n0" else {}} for x in names]
else:
    items = [{"metadata": {"name": x}, "spec": {"drivers": [{"name": "ebs.csi.aws.com", "allocatable": {"count": 26}}]}} for x in names]
print(json.dumps({"items": items}, indent=1))' "$3" "$NODES" "$TAINT"
}
run() { out="$( ok() { echo "$*"; }; check_volume_slots A 2>&1 )"; rc=$?; }
run; check "1 ノード (26 個) は、止める" test "$rc" = 1
check "不足している数を示す" grep -q '26 個' <<<"$out"
NODES=3; run; check "3 ノード (78 個) は、通す" test "$rc" = 0
NODES=2; TAINT=NoSchedule; run; check "Pod を置けないノードは、数えない" test "$rc" = 1
NODES=1; TAINT=""; MIN_VOLUME_SLOTS=0; run; check "MIN_VOLUME_SLOTS=0 は、確認しない" test "$rc" = 0; unset MIN_VOLUME_SLOTS
TOPOLOGY=multi; run; check "multi は、確認しない" test "$rc" = 0; TOPOLOGY=single
FAIL=1; run; check "上限を読めないときは、止めない" test "$rc" = 0
check "読めないことは、警告する" grep -q 'WARN' <<<"$out"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
