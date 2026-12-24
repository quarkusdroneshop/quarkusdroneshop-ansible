#!/usr/bin/env bash
# 進み具合 (@@STAGE の記録)・所要時間・失敗の要約・二重実行の防止・タイムアウトを試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; whoami) echo u ;; esac\nexit 0\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" NO_COLOR=1 "$ROOT/droneshop.sh" up "$@" --config "$W/c.env" 2>&1; echo "rc=$?"; }

# 成功
o="$(DRONESHOP_TEST_PLAN='test-ok:ALL test-ok:A' run)"
check "進み具合 (n/total) を出す" grep -q "(3/3)" <<<"$o"
check "ステージごとの所要時間を出す" grep -q "ステージごとの所要時間" <<<"$o"
check "合計時間を出す" grep -q "合計 0:0" <<<"$o"
f="$(ls "$W/state/logs"/*.stages | head -1)"
check "記録ファイルに start / ok がある" bash -c "grep -c ' start ' '$f' | grep -q 3 && grep -c ' ok ' '$f' | grep -q 3"
check "記録の形式 (@@STAGE 時刻 ステージ サイト 状態 秒)" grep -Eq '^@@STAGE [0-9]+ test-ok (A|B) (start|ok) [0-9]+$' "$f"
check "実行後に、ロックが残らない" bash -c "! ls '$W/state' | grep -q '^lock-'"
o="$(STAGE_MARKERS=1 DRONESHOP_TEST_PLAN='test-ok:A' run)"
check "STAGE_MARKERS=1 で、画面にも @@STAGE を出す" grep -q "^@@STAGE .* test-ok A ok" <<<"$o"

# 失敗
o="$(DRONESHOP_TEST_PLAN='test-ok:A test-fail:ALL test-ok:A' run)"
check "失敗: 終了コードが 7" grep -q "rc=7" <<<"$o"
check "失敗: ステージ・サイト・番号を出す" grep -q "ステージ 'test-fail' (site=A) が失敗しました (exit 7" <<<"$o"
check "失敗: ログの末尾を出す" grep -q "| エラー: test-fail A" <<<"$o"
check "失敗: ここまでの所要時間を出す" grep -q "ここまでの所要時間" <<<"$o"
check "失敗: 再開のコマンドを出す" grep -q "\-\-from test-fail" <<<"$o"
check "失敗しても、ロックが残らない" bash -c "! ls '$W/state' | grep -q '^lock-'"

# タイムアウト
t0=$SECONDS
o="$(STAGE_TIMEOUT=2 DRONESHOP_TEST_PLAN='test-hang:A' run)"
check "タイムアウト: 終了コード 124" grep -q "rc=124" <<<"$o"
check "タイムアウト: 打ち切りを知らせる" grep -q "上限 2 秒を超えた" <<<"$o"
check "タイムアウト: 60 秒待たずに終わる" test $((SECONDS-t0)) -lt 30
check "タイムアウト: 記録に timeout が残る" grep -q " test-hang A timeout " "$(ls -t "$W/state/logs"/*.stages | head -1)"
o="$(STAGE_TIMEOUT_TEST_HANG=2 DRONESHOP_TEST_PLAN='test-hang:A' run)"
check "ステージごとの上限 (STAGE_TIMEOUT_<名前>) が効く" grep -q "rc=124" <<<"$o"

# 二重実行の防止
mkdir "$W/state/lock-A"; sleep 30 & bg=$!; echo "$bg" > "$W/state/lock-A/pid"; echo "droneshop.sh up" > "$W/state/lock-A/cmd"
o="$(DRONESHOP_TEST_PLAN='test-ok:A' run)"
check "二重実行: 別の実行が動いていれば、止める" grep -q "別の実行 (PID $bg) が使っています" <<<"$o"
check "二重実行: 止めたときは、他の実行のロックを消さない" test -d "$W/state/lock-A"
o="$(DRONESHOP_TEST_PLAN='test-ok:B' run)"
check "二重実行: 別のサイトは、動く" grep -q "rc=0" <<<"$o"
kill "$bg" 2>/dev/null; wait "$bg" 2>/dev/null
o="$(DRONESHOP_TEST_PLAN='test-ok:A' run)"
check "古いロック (PID が無い) は、回収して動く" bash -c "grep -q '古いロックを回収' <<<'$o' && grep -q 'rc=0' <<<'$o'"

# dry-run はロックも記録も作らない
rm -rf "$W/state/logs"
o="$(DRONESHOP_TEST_PLAN='test-ok:A' run --dry-run)"
check "dry-run: ロックを作らない" bash -c "! ls '$W/state' | grep -q '^lock-'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
