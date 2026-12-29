#!/usr/bin/env bash
# aiagent.sh の _kc_ensure_user を、偽の curl で試す。Keycloak には触れない。
cd "$(dirname "$0")/.."
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
NG=0; check() { local m="$1"; shift; if "$@"; then echo "  OK   $m"; else echo "  NG   $m"; NG=1; fi; }
YELLOW= GREEN= RESET= base_url=https://kc.example/admin/realms keycloak_realm=ai-agent
_kc_token() { echo t; }
curl() {
    printf '%s\n' "$*" >> "$W/args"
    case "$*" in
        *reset-password*) cat >> "$W/body"; echo >> "$W/body"; printf 204 ;;
        *"-X POST"*) touch "$W/created" ;;
        *) if [ -f "$W/created" ]; then echo '[{"id":"u1"}]'; else echo '[]'; fi ;;
    esac
}
eval "$(sed -n '/^_kc_ensure_user() {/,/^}/p' script/aiagent.sh)"
_kc_ensure_user someone 'Pw-"x1' '{}' >/dev/null
check "無ければ作る" test -f "$W/created"
check "パスワードを、一時ではなく設定する" grep -q '"temporary": false' "$W/body"
check "パスワードを、引数に出さない" bash -c "! grep -q 'Pw-' '$W/args'"
: > "$W/body"; _kc_ensure_user someone 'Pw-2' '{}' >/dev/null
check "作成済みでも、そろえる" grep -q 'Pw-2' "$W/body"
: > "$W/body"; KEYCLOAK_KEEP_PASSWORDS=1 _kc_ensure_user someone 'Pw-3' '{}' >/dev/null
check "KEYCLOAK_KEEP_PASSWORDS=1 は、変えない" test ! -s "$W/body"
exit $NG
