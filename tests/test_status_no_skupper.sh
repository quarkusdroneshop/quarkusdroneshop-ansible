#!/usr/bin/env bash
# status: skupper CLI が無くても、失敗しない (Rundeck のコンテナには、skupper が無い)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/state" "$W/bin"
printf 'SITES="A DH"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_DH_API=https://api.ocp.ddddd.sandbox3.opentlc.com:6443\n' > "$W/c.env"
: > "$W/state/kubeconfig-A"; : > "$W/state/kubeconfig-DH"
printf '#!/bin/sh\ncase "$1" in whoami) echo admin;; *) echo "No resources found";; esac\nexit 0\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
# skupper を含まない PATH (oc は偽物。基本のコマンドだけ)
mkdir "$W/sys"; for c in sh bash env sed awk grep head tail cat tr cut sort dirname basename mktemp date wc python3 stat id uname rm; do p="$(command -v $c)" && ln -sf "$p" "$W/sys/$c"; done
out="$(PATH="$W/bin:$W/sys" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" status --config "$W/c.env" 2>&1)"; rc=$?
check "skupper が無くても、status は成功する" [ "$rc" = 0 ]
check "skupper を飛ばしたと表示する" grep -q "skupper CLI が無いため" <<<"$out"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
