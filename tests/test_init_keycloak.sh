#!/usr/bin/env bash
# droneshop.sh init の「Keycloak のユーザーのパスワード」の質問を、偽の oc で試す。クラスターにも AWS にも触れない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; esac\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
API="https://api.ocp.aaaaa.sandbox1.opentlc.com:6443"
P1="SECRET-NMUSHINO-111"; P2="SECRET-USERS-222"
# 入力: A の URL、認証 1、B・C・DH・F は空、ディスクサイズ空、LLM は 3 (後で)、そのあと nmushino と user1〜3 のパスワード
run() { local cfg="$1"; shift; { printf '%s\n1\n\n\n\n\n\n' "$API"; printf '3\n'; printf '%s\n' "$@"; } | env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" init --config "$cfg" 2>&1; }
o="$(run "$W/k.env" "$P1" "$P2")"
check "nmushino のパスワードを、secrets.env (0600) に保存する" bash -c "grep -q '^KEYCLOAK_INITIAL_USER_PASSWORD=$P1' '$W/state/secrets.env' && [ \"\$(stat -f %Lp '$W/state/secrets.env' 2>/dev/null || stat -c %a '$W/state/secrets.env')\" = 600 ]"
check "user1〜3 のパスワードを、secrets.env に保存する" grep -q "^KEYCLOAK_USER_PASSWORD=$P2" "$W/state/secrets.env"
check "clusters.env には書かない" bash -c "! grep -q -e '$P1' -e '$P2' '$W/k.env'"
check "画面に出さない" bash -c "! grep -q -e '$P1' -e '$P2' <<<'$o'"
o="$(run "$W/k.env" "" "")"
check "空 Enter は、保存済みを変えない" bash -c "grep -q '^KEYCLOAK_INITIAL_USER_PASSWORD=$P1' '$W/state/secrets.env' && grep -q '^KEYCLOAK_USER_PASSWORD=$P2' '$W/state/secrets.env'"
printf 'ENABLE_AIAGENT=0\n' > "$W/n.env"; o="$(run "$W/n.env")"
check "ENABLE_AIAGENT=0 なら、質問を出さない" bash -c "! grep -q 'Keycloak のユーザー' <<<'$o'"
echo "OK=$ok NG=$ng"; [ "$ng" = 0 ]
