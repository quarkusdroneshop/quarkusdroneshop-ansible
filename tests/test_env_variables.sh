#!/usr/bin/env bash
# files/env.variables (イメージに入る) が、改行で終わること。
# 終わらないと、あとから追記する AMQ_STREAMS=y が、コメント行につながり (# ENV VARSAMQ_STREAMS=y)、amq タグが、付かない
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
check "files/env.variables は、改行で終わる" bash -c "[ -z \"\$(tail -c1 '$ROOT/files/env.variables')\" ]"
cp "$ROOT/files/env.variables" "$W/env.variables"
echo "AMQ_STREAMS=y" >> "$W/env.variables"; echo "CONFIGURE_POSTGRES=y" >> "$W/env.variables"
check "追記した AMQ_STREAMS が、独立した行になり、amq タグが付く" bash -c "grep -qx 'AMQ_STREAMS=y' '$W/env.variables' && grep -qx 'CONFIGURE_POSTGRES=y' '$W/env.variables'"
check "コメント行が、変数名に、つながらない" bash -c "! grep -q 'VARSAMQ' '$W/env.variables'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
