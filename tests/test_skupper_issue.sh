#!/bin/bash
# skupper のトークン発行 (skupper は偽物)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir "$W/bin"
cat > "$W/bin/skupper" <<'SH'
#!/bin/bash
case " $* " in *" -r "*|*" -e "*) echo "unknown shorthand flag" >&2; exit 1 ;; esac
[ "${FAKE_FAIL:-0}" = 1 ] && exit 1
echo "$*" > "${ARGS_LOG:-/dev/null}"
echo token > "$3"
SH
chmod +x "$W/bin/skupper"; export PATH="$W/bin:$PATH"
eval "$(awk '/^_skupper_issue\(\)/{f=1} f{print} f&&/^}/{exit}' "$ROOT/script/ocpdeploy.sh")"
ok=0; ng=0
check() { if eval "$2"; then ok=$((ok+1)); echo "OK: $1"; else ng=$((ng+1)); echo "NG: $1"; fi; }
( _skupper_issue "$W/t.yaml" ns ); check "発行できる" '[ $? = 0 ] && [ -s "$W/t.yaml" ]'
( FAKE_FAIL=1 _skupper_issue "$W/t.yaml" ns ) 2>/dev/null; rc=$?
check "失敗は止まり、古いファイルを残さない" '[ $rc = 1 ] && [ ! -e "$W/t.yaml" ]'
( export ARGS_LOG="$W/args"; unset SKUPPER_TOKEN_EXPIRY; _skupper_issue "$W/t.yaml" ns ); check "期限の既定は 4 時間" 'grep -q -- "--expiration-window 4h " "$W/args"'
( export ARGS_LOG="$W/args" SKUPPER_TOKEN_EXPIRY=30m; _skupper_issue "$W/t.yaml" ns ); check "期限は変数で変えられる" 'grep -q -- "--expiration-window 30m " "$W/args"'
check "直接の token issue は残っていない" '[ "$(grep -cE "^[^#]*skupper token issue " "$ROOT/script/ocpdeploy.sh")" = 1 ]'
echo "結果: ${ok} OK / ${ng} NG"; [ "$ng" = 0 ]
