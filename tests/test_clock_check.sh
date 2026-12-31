#!/usr/bin/env bash
# 時計のずれの確認 (script/lib/clock-check.sh) を、偽の curl で試す。ネットワークには接続しない。
#   使い方: ./tests/test_clock_check.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
. "$ROOT/script/lib/clock-check.sh"
OFFSET=0
curl() { [ "$OFFSET" = none ] && return 1; python3 -c 'import sys,time,email.utils; print("Date: "+email.utils.formatdate(time.time()+int(sys.argv[1]),usegmt=True)+"\r")' "$OFFSET"; }
rc() { OFFSET="$1"; o="$(clock_skew_check 2>&1)"; r=$?; }
rc 0;    check "ずれが無ければ、進む" test "$r" = 0
rc 120;  check "2 分のずれは、進む" test "$r" = 0
rc 720;  check "12 分の遅れは、止める" test "$r" = 1
RUNNER_IN_CONTAINER=1; rc 720; check "Runner では、直すコマンドを出す" grep -q 'restart chronyd' <<<"$o"
rc -720; check "進みすぎも、止める" test "$r" = 1
rc none; check "時刻が取れなければ、止めない" test "$r" = 0
check "構築の開始と、ディスク拡張で呼んでいる" bash -c "grep -q 'clock_skew_check' '$ROOT/droneshop.sh' && grep -q 'clock_skew_check' '$ROOT/script/node-disk-expand.sh'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
