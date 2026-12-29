#!/usr/bin/env bash
# RHDH のバイナリビルドは、Dockerfile が COPY するものだけを送る
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
RED=""; RESET=""
eval "$(sed -n '/^_make_build_context() {/,/^}/p' "$ROOT/script/developer-hub.sh")"

mkdir -p "$T/src/plugins/p1/dist-dynamic/node_modules/x" "$T/src/node_modules/big"
touch "$T/src/bundle.tar.gz" "$T/src/plugins/p1/dist-dynamic/node_modules/x/i.js" "$T/src/node_modules/big/f"
printf 'FROM base\nCOPY bundle.tar.gz /opt/\nCOPY plugins/p1/dist-dynamic /opt/p1\nCOPY --from=build /a /b\n' > "$T/src/df"

fail=0
check() { if eval "$2"; then echo "OK: $1"; else echo "NG: $1"; fail=1; fi; }
ctx=$(TMPDIR="$T" _make_build_context "$T/src" df)
check "Dockerfile を入れる"            '[ -f "$ctx/df" ]'
check "COPY するファイルを入れる"      '[ -f "$ctx/bundle.tar.gz" ]'
check "dist-dynamic の依存も入れる"    '[ -f "$ctx/plugins/p1/dist-dynamic/node_modules/x/i.js" ]'
check "ルートの node_modules は入れない" '[ ! -e "$ctx/node_modules" ]'
rm "$T/src/bundle.tar.gz"
check "足りないファイルがあれば失敗する" '! TMPDIR="$T" _make_build_context "$T/src" df >/dev/null 2>&1'
exit $fail
