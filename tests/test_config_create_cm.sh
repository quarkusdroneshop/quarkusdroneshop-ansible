#!/usr/bin/env bash
# config ステージ: droneshop-config が無い新しいクラスターでも、ひな形から作ってから、同期する (偽の oc)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/state"; : > "$W/state/kubeconfig-A"; : > "$W/state/kubeconfig-B"
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox2.opentlc.com:6443\n' > "$W/c.env"
# 偽の oc: cm は、apply されるまで無い。ns はある。呼び出しを記録する
cat > "$W/bin/oc" <<SH
#!/bin/sh
echo "oc \$*" >> "$W/calls"
case "\$*" in
  *"get cm droneshop-config"*) [ -f "$W/applied" ] && exit 0 || exit 1 ;;
  *"get ns "*) exit 0 ;;
  *"get route"*) echo '{"items":[{"metadata":{"name":"apicurio"},"spec":{"host":"apicurio.apps.test"}}]}' ;;
  *"apply -f"*droneshop-configmap.yaml*) touch "$W/applied"; exit 0 ;;
  *"get ingresses"*) echo apps.ocp.aaaaa.sandbox1.opentlc.com ;;
  *"whoami"*) echo admin ;;
esac
exit 0
SH
chmod +x "$W/bin/oc"
out="$(PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" up --only config --config "$W/c.env" 2>&1)"; rc=$?
check "ConfigMap が無くても、config ステージは、成功する" [ "$rc" = 0 ]
check "ひな形を、適用してから、patch する" bash -c "a=\$(grep -n 'apply -f.*droneshop-configmap.yaml' '$W/calls' | head -1 | cut -d: -f1); p=\$(grep -n 'patch cm droneshop-config' '$W/calls' | head -1 | cut -d: -f1); [ -n \"\$a\" ] && [ -n \"\$p\" ] && [ \"\$a\" -lt \"\$p\" ]"
check "作ったことを表示する" grep -q "ひな形から作ります" <<<"$out"
command rm -f "$W/calls"; touch "$W/applied"
PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" up --only config --config "$W/c.env" >/dev/null 2>&1
check "既にあれば、apply しない (上書きしない)" bash -c "! grep -q 'apply -f' '$W/calls' && grep -q 'patch cm droneshop-config' '$W/calls'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
