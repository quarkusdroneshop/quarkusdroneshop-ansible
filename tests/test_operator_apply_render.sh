#!/usr/bin/env bash
# playbooks/operator-install.yml の「マニフェストを適用する」が、oc apply に渡す内容を、偽の oc で確かめる。
# vars/operators.yml の全 Operator について、渡す内容が、1 つの List (JSON) になり、'\n' の文字がそのまま入っていないこと。
# (複数ドキュメントを '---\n' でつないでいたとき、\n が改行にならず、Tekton で oc apply が失敗した)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
command -v ansible-playbook >/dev/null 2>&1 || { echo "ansible-playbook が無いため、飛ばします"; exit 0; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/out"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
n=$(ls "$FAKE_OUT" | wc -l | tr -d ' '); cat > "$FAKE_OUT/apply-$n.json"
S
chmod +x "$W/bin/oc"
python3 - "$ROOT" "$W" <<'PY'
import sys,re,yaml
root,w=sys.argv[1:3]
s=open(root+'/playbooks/operator-install.yml').read()
i=s.index('    - name: "{{ op.name }}: マニフェストを適用する"'); j=s.index('    - name: "{{ op.name }}: CRD が現れるのを待つ"')
ops=yaml.safe_load(open(root+'/vars/operators.yml'))
lst=next(v for v in ops.values() if isinstance(v,list))
open(w+'/pb.yml','w').write("""- hosts: localhost
  gather_facts: false
  vars:
    repo_root: %s
    catalog_channel: {stdout: ''}
  vars_files: [%s/vars/operators.yml]
  tasks:
    - ansible.builtin.include_tasks: %s/one.yml
      loop: "{{ %s }}"
      loop_control: {loop_var: op}
""" % (root,root,w,[k for k,v in ops.items() if isinstance(v,list)][0]))
open(w+'/one.yml','w').write(s[i:j])
open(w+'/n','w').write(str(len(lst)))
PY
env PATH="$W/bin:$PATH" FAKE_OUT="$W/out" ansible-playbook "$W/pb.yml" >"$W/log" 2>&1
N="$(cat "$W/n")"
check "全 Operator ($N 件) で、ansible が成功する" bash -c "grep -q 'failed=0' '$W/log'"
check "oc apply に渡した内容が、Operator の数だけある" test "$(ls "$W/out" | wc -l | tr -d ' ')" = "$N"
check "どれも、List (JSON) で、items が 1 件以上ある" python3 - "$W/out" <<'PY'
import json,glob,sys
for f in glob.glob(sys.argv[1]+'/*.json'):
    d=json.load(open(f))
    assert d['kind']=='List' and d['items'], f
PY
check "'\\n' の文字が、そのまま入っていない" bash -c "! grep -l '\\\\\\\\n' '$W/out'/*.json | grep -q ."
check "Tekton は、OperatorGroup と Subscription の 2 件 (TektonConfig は除く)" python3 - "$W/out" <<'PY'
import json,glob,sys
ok=False
for f in glob.glob(sys.argv[1]+'/*.json'):
    k=[i['kind'] for i in json.load(open(f))['items']]
    if k==['OperatorGroup','Subscription']: ok=True
assert ok
PY
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
