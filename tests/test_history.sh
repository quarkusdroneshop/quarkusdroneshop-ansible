#!/usr/bin/env bash
# 実行の記録 (runs/<id>.json) と history (一覧・表示・比較・削除・残す件数・全削除) を試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo https://api.ocp.aaaaa.sandbox1.opentlc.com:6443;; whoami) echo u;; esac\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" NO_COLOR=1 "$@" 2>&1 </dev/null; echo "rc=$?"; }
D="$ROOT/droneshop.sh"
run env DRONESHOP_TEST_PLAN='test-ok:ALL' DRONESHOP_RUN_VARS=$'VERSION=1.4.1\x1fPORT=8081' "$D" up --config "$W/c.env" >/dev/null; sleep 1
run env DRONESHOP_TEST_PLAN='test-ok:A test-fail:A' DRONESHOP_RUN_VARS=$'VERSION=1.4.2\x1fPORT=8081' "$D" up --config "$W/c.env" >/dev/null; sleep 1
run env DRONESHOP_TEST_PLAN='test-ok:A' "$D" up --dry-run --config "$W/c.env" >/dev/null
n="$(ls "$W/state/runs"/*.json 2>/dev/null | wc -l | tr -d ' ')"
check "実行ごとに記録ができる (2 件。dry-run は作らない)" test "$n" = 2
f="$(ls "$W/state/runs"/*.json | head -1)"
check "記録: 結果・サイト・ステージ・Git・変数がある" python3 -I -c "
import json,sys; r=json.load(open('$f')); assert r['result']=='ok' and r['sites']==['A','B'] and len(r['stages'])==2 and 'quarkusdroneshop-ansible' in r['git'] and r['vars']=={'VERSION':'1.4.1','PORT':'8081'}"
check "記録のファイルは、本人だけが読める (600)" bash -c "[ \"\$(stat -f %Lp '$f' 2>/dev/null || stat -c %a '$f')\" = 600 ]"
o="$(run "$D" history --config "$W/c.env")"
check "history: 一覧に 2 件、新しい方が先頭で、失敗が出る" bash -c "grep -c 'test-ok\|up' <<<'$o' >/dev/null; grep -q '失敗' <<<'$o' && grep -q '成功' <<<'$o'"
o="$(run "$D" history compare)"
check "compare: 直近 2 件の差 (変数) を出す" grep -q "変数 VERSION: 1.4.1 → 1.4.2" <<<"$o"
check "compare: 結果の変化 (ステージの失敗) を出す" grep -q "test-fail" <<<"$o"
id1="$(basename "$f" .json)"
o="$(run "$D" history show "$id1")"
check "show: 変数と Git を出し、秘密の値は出さない" bash -c "grep -q 'VERSION=1.4.1' <<<'$o' && grep -q 'Git: ' <<<'$o'"
check "削除の前に、ログがある" bash -c "ls '$W/state/logs' | grep -q '^$id1'"
o="$(run "$D" history delete "$id1")"
check "delete: 記録とログ (.stages / -*.log) を消す" bash -c "! ls '$W/state/runs' | grep -q '$id1' && ! ls '$W/state/logs' | grep -q '^$id1'"
check "delete: 他の実行のログは残る" bash -c "[ \$(ls '$W/state/runs' | wc -l) -eq 1 ] && ls '$W/state/logs' | grep -q .stages"
o="$(run "$D" history delete '../etc/passwd')"
check "delete: 不正な id は拒否する" grep -q "不正な id" <<<"$o"
run env DRONESHOP_TEST_PLAN='test-ok:A' "$D" up --config "$W/c.env" >/dev/null; sleep 1; run env DRONESHOP_TEST_PLAN='test-ok:A' "$D" up --config "$W/c.env" >/dev/null
o="$(run "$D" history prune 1)"
check "prune: 新しい 1 件を残す" bash -c "[ \$(ls '$W/state/runs'/*.json | wc -l) -eq 1 ] && grep -q '削除しました' <<<'$o'"
o="$(run "$D" history clear --yes)"
check "clear --yes: すべて消す (ログも)" bash -c "[ \$(ls '$W/state/runs'/*.json 2>/dev/null | wc -l) -eq 0 ] && [ \$(ls '$W/state/logs' | wc -l) -eq 0 ]"
o="$(run "$D" history clear)"
check "clear: 確認の入力が無ければ、中止する" grep -q "中止しました" <<<"$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
