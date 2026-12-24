#!/bin/bash
# rhdh-scaffolder のシークレットの用意と、secrets-rhdh への反映 (oc は偽物)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export DRONESHOP_STATE_DIR="$W/state"; unset RHDH_SCAFFOLDER_CLIENT_SECRET
. "$ROOT/script/lib/scaffolder-secret.sh"
ok=0; ng=0
check() { if eval "$2"; then ok=$((ok+1)); echo "OK: $1"; else ng=$((ng+1)); echo "NG: $1"; fi; }

a="$(scaffolder_secret)"; b="$(scaffolder_secret)"
check "初回に作り、2 回目も同じ値" '[ ${#a} -eq 64 ] && [ "$a" = "$b" ]'
check "secrets.env に 1 行、権限 600" '[ "$(grep -c ^RHDH_SCAFFOLDER_CLIENT_SECRET= "$W/state/secrets.env")" = 1 ] && ls -l "$W/state/secrets.env" | grep -q "^-rw-------"'
printf 'LLM_API_KEY=x' > "$W/state/secrets.env"; scaffolder_secret >/dev/null
check "改行の無い行の後ろに足しても壊れない" 'grep -qx LLM_API_KEY=x "$W/state/secrets.env"'
check "環境変数を優先" '[ "$(RHDH_SCAFFOLDER_CLIENT_SECRET=mine scaffolder_secret)" = mine ]'
check "引用符を含む値は拒否" '! RHDH_SCAFFOLDER_CLIENT_SECRET="a\"b" scaffolder_secret 2>/dev/null'

mkdir "$W/bin"; printf '#!/bin/bash\necho "$*" >> "%s/args"; cat > "%s/stdin"\n' "$W" "$W" > "$W/bin/oc"; chmod +x "$W/bin/oc"
eval "$(awk '/^_apply_scaffolder_secret\(\)/{f=1} f{print} f&&/^}/{exit}' "$ROOT/script/developer-hub.sh")"
PATH="$W/bin:$PATH" RHDH_NAMESPACE=ns RHDH_SCAFFOLDER_CLIENT_SECRET=s3cr3t _apply_scaffolder_secret
check "値は標準入力で渡し、引数に出さない" 'grep -q s3cr3t "$W/stdin" && ! grep -q s3cr3t "$W/args"'
check "secrets-rhdh.yaml の適用の直後に、毎回入れ直す" '[ "$(grep -A1 -E "oc apply -f \"(\\\$SECRETS_FILE|\\\$REPO_ROOT/openshift/secrets-rhdh.yaml)\"" "$ROOT/script/developer-hub.sh" | grep -c "_apply_scaffolder_secret ||")" = 2 ]'
echo "結果: ${ok} OK / ${ng} NG"; [ "$ng" = 0 ]
