#!/usr/bin/env bash
# サイトの並行実行 (PARALLEL=1) と、時刻付きのログを試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; whoami) echo u ;; esac\nexit 0\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { command rm -rf "$W/state"; env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" NO_COLOR=1 "$ROOT/droneshop.sh" up --config "$W/c.env" 2>&1; echo "rc=$?"; }
line() { grep -nF "$1" <<<"$o" | head -1 | cut -d: -f1; }
stages() { cat "$W/state/logs"/*.stages; }

o="$(PARALLEL=1 PARALLEL_STAGES=test-nap DRONESHOP_TEST_PLAN='test-nap:ALL test-ok:A' run)"
check "並行: 成功する" grep -q "rc=0" <<<"$o"
check "並行: 見出しを先にまとめて出す" test "$(line '[test-nap] site=B (2/3) ∥')" -lt "$(line '[A] test-nap A')"
check "並行: 画面の行に、サイトを付ける" grep -q "^\[B\] test-nap B" <<<"$o"
check "並行: 同時に始まる" test "$(stages | awk '$3=="test-nap"&&$5=="start"{print $2}' | sort | awk 'NR==1{a=$1}END{print ($1-a<=1)?1:0}')" = 1
check "並行: サイトごとの記録と所要時間" test "$(stages | grep -c ' test-nap [AB] ok ')" = 2
check "並行: 後のステージの番号が続く" grep -q "site=A (3/3)" <<<"$o"
check "時刻付きのログを残す" bash -c "grep -qE '^[0-9]{2}:[0-9]{2}:[0-9]{2} test-nap A' '$W'/state/logs/*-test-nap-A.timed.log"
check "元のログには、時刻を付けない" bash -c "grep -qx 'test-nap A' '$W'/state/logs/*-test-nap-A.log"
check "ロックが残らない" bash -c "! ls '$W/state' | grep -q '^lock-'"

o="$(PARALLEL=1 PARALLEL_STAGES=test-fail DRONESHOP_TEST_PLAN='test-fail:ALL test-ok:A' run)"
check "並行の失敗: 終了コードを返し、後のステージは実行しない" bash -c 'grep -q "rc=7" <<<"$1" && ! grep -q "\[test-ok\]" <<<"$1"' _ "$o"
check "並行の失敗: 両方のサイトを報告する" test "$(grep -c "ステージ 'test-fail' (site=.) が失敗" <<<"$o")" = 2
o="$(PARALLEL=1 PARALLEL_STAGES=test-hang STAGE_TIMEOUT_TEST_HANG=2 DRONESHOP_TEST_PLAN='test-hang:ALL' run)"
check "並行の時間切れ: 両方のサイトを打ち切る" bash -c 'grep -q "rc=124" <<<"$1"' _ "$o"
check "並行の時間切れ: 記録に残る" test "$(stages | grep -c ' test-hang [AB] timeout ')" = 2
o="$(PARALLEL_STAGES=test-nap DRONESHOP_TEST_PLAN='test-nap:ALL' run)"
check "PARALLEL を指定しなければ、順番のまま" bash -c 'grep -q "rc=0" <<<"$1" && ! grep -q "∥" <<<"$1"' _ "$o"

o="$(PARALLEL=1 PARALLEL_STAGES=test-nap PARALLEL_FIRST_STAGES=test-nap DRONESHOP_TEST_PLAN='test-nap:ALL test-ok:A' run)"
check "先行サイト: 成功し、番号が続く" bash -c 'grep -q "rc=0" <<<"$1" && grep -q "site=A (3/3)" <<<"$1"' _ "$o"
check "先行サイト: A が終わってから B を始める" test "$(line '✓ [test-nap] site=A')" -lt "$(line '[test-nap] site=B (2/3) ∥')"
o="$(PARALLEL=1 PARALLEL_STAGES=test-fail PARALLEL_FIRST_STAGES=test-fail DRONESHOP_TEST_PLAN='test-fail:ALL' run)"
check "先行サイトの失敗: 後のサイトは始めない" bash -c 'grep -q "rc=7" <<<"$1" && ! grep -q "site=B (2/2) ∥" <<<"$1"' _ "$o"

W="$W" ROOT="$ROOT" python3 -I - <<'PY' && ok=$((ok+1)) || ng=$((ng+1))
import os, sys
sys.path.insert(0, os.environ["ROOT"] + "/webui")
import estimate
steps = [("operators", "A"), ("operators", "B"), ("x", "A")]
past = {("operators", "A"): 100, ("operators", "B"): 300, ("x", "A"): 10}
good = (estimate.total(steps, past, {"operators"}) == (310, 0) and estimate.total(steps, past) == (410, 0)
        and estimate.remaining(steps, past, 2, "operators", "B", 50, {"operators"}, [])["seconds"] == 260
        and estimate.remaining(steps, past, 2, "operators", "B", 50, {"operators"}, ["B"])["seconds"] == 60)
print(("  OK   " if good else "  NG   ") + "目安: 並行するステージは、いちばん長いサイトで数える")
sys.exit(0 if good else 1)
PY
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
