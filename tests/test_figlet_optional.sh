#!/usr/bin/env bash
# figlet は、見出しの飾りだけ。無くても、スクリプトが止まらない (Rundeck のコンテナには、figlet が無い)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
check "figlet の呼び出しは、すべて、無いときの代わりを持つ" bash -c "! grep -hE '^[[:space:]]*figlet ' '$ROOT'/script/*.sh '$ROOT/droneshop.sh' | grep -v '||' | grep -q ."
# figlet を含まない PATH で、見出しの 1 行が、止まらずに動く
mkdir "$W/sys"; for c in sh bash echo; do p="$(command -v $c)" && ln -sf "$p" "$W/sys/$c"; done
line="$(grep -h '^figlet "droneshop"' "$ROOT/script/ocpdeploy.sh")"
check "figlet が無い PATH で、見出しの行が、成功して、代わりを出す" bash -c "out=\$(PATH='$W/sys' bash -c 'set -e; $line; echo done' 2>&1); grep -q '=== droneshop ===' <<<\"\$out\" && grep -q done <<<\"\$out\""
check "doctor は、figlet が無くても、失敗にしない" bash -c "grep -q 'elif \[ \"\$t\" = figlet \]' '$ROOT/droneshop.sh'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
