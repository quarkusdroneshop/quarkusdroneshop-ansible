#!/usr/bin/env bash
# playbooks/publish-apps.yml: 偽の push-images.sh で、呼び方を確かめる。ビルドも公開もしない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v ansible-playbook >/dev/null || { echo "  SKIP ansible-playbook がありません"; exit 0; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
mkdir -p "$T/ansible/playbooks"; cp "$ROOT/playbooks/publish-apps.yml" "$T/ansible/playbooks/"
for r in datamesh-console datamesh-gangiperformancesuite datamesh-yatasecurityinsight; do
    mkdir -p "$T/$r/deploy"
    printf '#!/bin/sh\necho "%s $*" >> "%s/log"\n[ "%s" != "$FAIL" ]\n' "$r" "$T" "$r" > "$T/$r/deploy/push-images.sh"
    chmod +x "$T/$r/deploy/push-images.sh"
done
run() { rm -f "$T/log"; ansible-playbook -i localhost, "$T/ansible/playbooks/publish-apps.yml" "$@" >"$T/out" 2>&1; }
lines() { cat "$T/log" 2>/dev/null | tr '\n' '|'; }

run; check "既定は 3 つを latest" test "$(lines)" = "datamesh-console latest|datamesh-gangiperformancesuite latest|datamesh-yatasecurityinsight latest|"
run -e apps=console,yata -e console_tag=0.3.0 -e yata_tag=0.2.0 -e push=false
check "一部、タグ、ビルドだけ" test "$(lines)" = "datamesh-console 0.3.0 --no-push|datamesh-yatasecurityinsight 0.2.0 --no-push|"
run --check; rc=$?; check "--check は何も実行しない" test "$rc" = 0 -a ! -f "$T/log"
run -e 'gangi_tag=-x'; check "不正なタグは、止める" test $? != 0 -a ! -f "$T/log"
FAIL=datamesh-console run; rc=$?
check "失敗は失敗として返し、残りは実行する" test "$rc" != 0 -a "$(wc -l < "$T/log" | tr -d ' ')" = 3
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
