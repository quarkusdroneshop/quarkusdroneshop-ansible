#!/usr/bin/env bash
# Runner からの「イメージの公開 (Quay)」: 受け付け役と依頼側を、偽の ansible-playbook で通す。ビルドも公開もしない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; AP=""; trap '[ -z "$AP" ] || kill "$AP" 2>/dev/null; rm -rf "$T"' EXIT
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
printf '#!/bin/sh\nshift\necho "ran: $*"\nexit ${FAKE_RC:-0}\n' > "$T/fake"; chmod +x "$T/fake"
A="$ROOT/script/publish-agent.py"
req() { python3 -I "$A" request "$T/d" "$@" 2>&1; }

o="$(req console latest latest latest 0)"; rc=$?
check "受け付け役が無ければ、理由を出して失敗する" test "$rc" != 0 -a -n "$(grep 'runner.sh restart' <<<"$o")"
PUBLISH_ANSIBLE="$T/fake" python3 "$A" serve "$T/d" & AP=$!
o="$(req console,yata 0.3.0 latest 33cceca 0)"; rc=$?
check "対象とタグを渡して実行し、ログを返す" grep -q 'ran: -e apps=console,yata -e console_tag=0.3.0 -e gangi_tag=latest -e yata_tag=33cceca$' <<<"$o"
check "成功は 0" test "$rc" = 0
o="$(req gangi latest latest latest 1)"; check "確認だけは --check" grep -q -- '--check' <<<"$o"
o="$(req rhdh latest latest latest 0)"; rc=$?
check "知らない対象は実行しない" test "$rc" != 0 -a -z "$(grep 'ran:' <<<"$o")"
o="$(req console 'a;b' latest latest 0)"; rc=$?
check "不正なタグは実行しない" test "$rc" != 0 -a -z "$(grep 'ran:' <<<"$o")"
kill "$AP"; wait "$AP" 2>/dev/null
FAKE_RC=2 PUBLISH_ANSIBLE="$T/fake" python3 "$A" serve "$T/d" & AP=$!
sleep 1; req console latest latest latest 0 >/dev/null; check "失敗は終了コードを返す" test $? = 2

# droneshop.sh: 設定のタグと、ステージの絞り込みを渡す
: > "$T/clusters.env"; echo "GANGI_VERSION=0.4.0" >> "$T/clusters.env"
run() { PUBLISH_VIA_AGENT=0 PATH="$T/bin:$PATH" DRONESHOP_STATE_DIR="$T/state" CLUSTER_GUARD_DIR="$T/state" bash "$ROOT/droneshop.sh" publish-apps --config "$T/clusters.env" "$@" </dev/null 2>&1; }
mkdir -p "$T/bin"; cp "$T/fake" "$T/bin/ansible-playbook"
o="$(run --only gangi,yata --site A,B)"; check "droneshop.sh が、対象と設定のタグを渡す" grep -q 'apps=gangi,yata -e console_tag=latest -e gangi_tag=0.4.0 -e yata_tag=latest' <<<"$o"
o="$(run --only cicd)"; check "対象が無ければ止める" test $? != 0
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
