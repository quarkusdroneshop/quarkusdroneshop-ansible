#!/usr/bin/env bash
# CRD が既にあっても、enforce_channel と違う channel なら切り替える (偽の oc)。同じなら何もしない
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
command -v ansible-playbook >/dev/null 2>&1 || { echo "ansible-playbook が無いためスキップ"; exit 0; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin"
cat > "$W/bin/oc" <<SH
#!/bin/sh
echo "oc \$*" >> "$W/calls"
case "\$*" in
  "get crd"*) exit 0 ;;
  *"jsonpath={.spec.channel}"*) cat "$W/channel" ;;
  patch*) echo fast-2.1 > "$W/channel" ;;
  *installedCSV*) echo rhdh-operator.v2.1.1 ;;
  *"get csv"*) echo Succeeded ;;
esac
SH
chmod +x "$W/bin/oc"
cat > "$W/play.yml" <<SH
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    operator_wait_retries: 2
    operator_wait_delay: 0
    repo_root: "$ROOT"
    op: {name: RHDH, manifest: openshift/developer-hub-operator.yaml, subscription: rhdh-subscription, csv_namespace: rhdh-operator, crds: [backstages.rhdh.redhat.com], enforce_channel: fast-2.1, upgrade_csv_prefix: rhdh-operator.v2.1.}
  tasks:
    - include_tasks: "$ROOT/playbooks/operator-install.yml"
SH
run() { : > "$W/calls"; PATH="$W/bin:$PATH" ANSIBLE_LOCALHOST_WARNING=False ansible-playbook -i localhost, "$W/play.yml" >"$W/out" 2>&1; }
echo fast > "$W/channel"; run; rc=$?
check "channel が fast なら fast-2.1 に patch して成功する" bash -c "[ $rc = 0 ] && grep -q 'patch subscription rhdh-subscription.*fast-2.1' '$W/calls'"
run; rc=$?
check "既に fast-2.1 なら何も変えない" bash -c "[ $rc = 0 ] && ! grep -qE 'oc (patch|apply|create)' '$W/calls'"
check "vars/operators.yml の RHDH の channel がマニフェストと一致する" bash -c "grep -q 'enforce_channel: fast-2.1' '$ROOT/vars/operators.yml' && grep -qx '  channel: fast-2.1' '$ROOT/openshift/developer-hub-operator.yaml'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
