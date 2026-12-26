#!/usr/bin/env bash
# connectivitylink.sh deploy: MCP の入口だけを、apps ドメインで、DNSRecord と証明書付きで適用する (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
case "$*" in
  "apply -f -") cat >> "$APPLIED"; printf '\n---\n' >> "$APPLIED" ;;
  "apply -f "*) cat "${@: -1}" >> "$APPLIED" ;;
  *"route keycloak"*) echo kc.example ;;
  *ingresses.config*) echo apps.ocp.example.com ;;
  "get secret mcp-gateway-tls"*) [ -n "$HAS_TLS" ] ;;
  "get secret router-certs-default"*) echo '{"data":{"tls.crt":"Yw==","tls.key":"aw=="}}' ;;
  *"get gateway"*) echo elb.example.com ;;
  *"whoami --show-server"*) echo https://api.example.com:6443 ;;
  whoami*) echo tester ;;
esac
S
printf '#!/bin/bash\n:\n' > "$W/bin/figlet"; chmod +x "$W/bin/oc" "$W/bin/figlet"
export PATH="$W/bin:$PATH" APPLIED="$W/applied.yaml" CLUSTER_GUARD_DIR="$W/guard" DRONESHOP_STATE_DIR="$W/state" ASSUME_YES=1
run() { : > "$APPLIED"; bash "$ROOT/script/connectivitylink.sh" deploy > "$W/out" 2>&1; }
has() { grep -q -- "$1" "$APPLIED"; }
no() { ! grep -q -- "$1" "$APPLIED"; }

check "証明書が無く、コピーを指定しないときは中止する" bash -c '! bash "$0" deploy >/dev/null 2>&1' "$ROOT/script/connectivitylink.sh"
HAS_TLS=1 run; rc=$?; check "deploy が成功する" [ "$rc" = 0 ]
check "ホスト名は apps ドメインの下" has 'mcp.apps.ocp.example.com'
check "DNSRecord を作る" has 'dnsName: mcp.apps.ocp.example.com.'
check "ドメインサービスの API は載せない" no 'api-inventory\|api-https\|api.apps.ocp.example.com'
check "admin ロールだけを許可する" has 'value: admin'
check "利用者をヘッダーで渡す" has 'x-auth-username:'
check "レート制限は適用しない" no 'kind: RateLimitPolicy'
check "証明書があればコピーしない" no 'kind": *"Secret'
COPY_DEFAULT_CERT=1 run; check "指定したときは証明書をコピーする" has '"name": "mcp-gateway-tls"'
echo "ok=$ok ng=$ng"; [ "$ng" = 0 ]
