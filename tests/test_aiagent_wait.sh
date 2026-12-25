#!/bin/bash
# aiagent.sh の、ノード再起動と Keycloak の待ち (oc と curl は偽物)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
RED=; GREEN=; RESET=
for f in _wait_max_pods _wait_keycloak; do eval "$(awk -v f="$f" 'index($0,f"()")==1{p=1} p{print} p&&/^}/{exit}' "$ROOT/script/aiagent.sh")"; done
ok=0; ng=0
check() { if eval "$2"; then ok=$((ok+1)); echo "OK: $1"; else ng=$((ng+1)); echo "NG: $1"; fi; }
export MCP_WAIT_INTERVAL=0 KEYCLOAK_WAIT_INTERVAL=0

# 1,2 回目は API が止まり、次は古い上限、その後に反映
oc() { case "$*" in *"get nodes"*) n=$(($(cat "$W/n" 2>/dev/null || echo 0)+1)); echo $n > "$W/n"
        [ $n -le 2 ] && return 1; [ $n = 3 ] && echo 250 || echo "${PODS:-500}" ;; *) echo True ;; esac; }
( _wait_max_pods >/dev/null ); check "API が止まっても待ち、反映で進む" '[ $? = 0 ] && [ "$(cat "$W/n")" = 4 ]'
rm -f "$W/n"; ( PODS="500 250" MCP_WAIT_SECONDS=1 _wait_max_pods >/dev/null 2>&1 ); check "一部のノードが古いままなら失敗" '[ $? = 1 ]'

curl() { n=$(($(cat "$W/c" 2>/dev/null || echo 0)+1)); echo $n > "$W/c"; [ $n -lt 3 ] && { echo 000; return 7; }; echo 200; }
( set -euo pipefail; _wait_keycloak h ); check "Keycloak の応答を待つ" '[ $? = 0 ] && [ "$(cat "$W/c")" = 3 ]'
curl() { echo 503; }
( KEYCLOAK_WAIT_TRIES=3 _wait_keycloak h ); check "応答が無ければ失敗" '[ $? = 1 ]'
echo "結果: ${ok} OK / ${ng} NG"; [ "$ng" = 0 ]
