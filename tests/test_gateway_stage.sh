#!/usr/bin/env bash
# droneshop.sh の gateway ステージ: 指定したときだけ、aiagent の後に MCP の Gateway を作る (dry-run と偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; D="$ROOT/droneshop.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
API="https://api.ocp.ddddd.sandbox1.opentlc.com:6443"
printf 'SITES="DH"\nSITE_DH_API=%s\n' "$API" > "$W/c.env"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo "%s" ;; whoami) echo fake-user ;; esac\n' "$API" > "$W/bin/oc"; chmod +x "$W/bin/oc"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$@" 2>&1; }

check "up の gateway は、aiagent の次" bash -c "'$D' stages | sed -n 's/^up: *//p' | grep -q 'aiagent gateway '"
o="$(run "$D" up --only gateway --dry-run --config "$W/c.env")"
check "指定が無ければ、飛ばす" grep -q "ENABLE_MCP_GATEWAY!=1" <<<"$o"
o="$(run env ENABLE_MCP_GATEWAY=1 "$D" up --only gateway --dry-run --config "$W/c.env")"
check "指定すると、setup と deploy を呼ぶ" bash -c "grep -q 'connectivitylink.sh setup' <<<'$o' && grep -q 'connectivitylink.sh deploy' <<<'$o' && grep -q 'COPY_DEFAULT_CERT=1' <<<'$o'"
echo "ok=$ok ng=$ng"; [ "$ng" = 0 ]
