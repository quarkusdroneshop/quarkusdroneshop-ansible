#!/usr/bin/env bash
# connectivitylink.sh setup: GatewayClass を Kuadrant より先に作り、Istio を見つけられないときは Operator を再起動する (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
case "$*" in
  "apply -f -") grep -o 'kind: GatewayClass' >> "$LOG" ;;
  "apply -f "*kuadrant.yaml) echo "kuadrant" >> "$LOG" ;;
  "delete pod"*) echo "restart" >> "$LOG" ;;
  *'status}'*) if [ -n "$NEED_RESTART" ] && ! grep -q restart "$LOG"; then echo False; else echo True; fi ;;
  *'message}'*) echo "[Gateway API provider (istio / envoy gateway)] is not installed" ;;
  *"whoami --show-server"*) echo https://api.example.com:6443 ;;
esac
S
printf '#!/bin/bash\n:\n' > "$W/bin/figlet"; chmod +x "$W/bin/oc" "$W/bin/figlet"
export PATH="$W/bin:$PATH" LOG="$W/log" CLUSTER_GUARD_DIR="$W/guard" DRONESHOP_STATE_DIR="$W/state" KUADRANT_POLL_SECONDS=0 ASSUME_YES=1
run() { : > "$LOG"; bash "$ROOT/script/connectivitylink.sh" setup > "$W/out" 2>&1; }
order() { [ "$(tr '\n' ' ' < "$LOG")" = "$1" ]; }

run; check "GatewayClass を先に作る" order "kind: GatewayClass kuadrant "
NEED_RESTART=1 run; rc=$?; check "Istio を見つけられないときは、Operator を再起動して完了する" [ "$rc" = 0 ]
check "再起動は 1 回だけ" order "kind: GatewayClass kuadrant restart "
echo "ok=$ok ng=$ng"; [ "$ng" = 0 ]
