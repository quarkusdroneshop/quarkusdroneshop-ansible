#!/usr/bin/env bash
# A・B・C の Operator は、全部を適用してから完了を待つこと。DH は 1 つずつ。偽の oc で playbook を動かす
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v ansible-playbook >/dev/null || { echo "ansible-playbook が無いので、飛ばします"; exit 0; }
W="$(mktemp -d /tmp/opb.XXXXXX)"; trap 'command rm -rf "$W"' EXIT
cat > "$W/oc" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$OC_LOG"
case "$*" in
    "apply -f -") cat >/dev/null; : > "$OC_LOG.applied" ;;
    "get crd "*"-o name"|"get subscription "*"-o name") exit 1 ;;   # 導入済みかの確認は「まだ無い」と答える
    "get packagemanifest "*) echo stable ;;
    "get csv -n "*) printf '%s.v1 Succeeded\n' openshift-gitops-operator openshift-pipelines-operator-rh skupper-operator flink-kubernetes-operator serverless-operator ;;
    "get subscription "*installedCSV*) echo x.v1 ;;
    "get csv "*) echo Succeeded ;;
esac
exit 0
EOS
chmod +x "$W/oc"
ng=0
check() { if eval "$2"; then echo "  OK   $1"; else echo "  NG   $1"; ng=1; fi; }
run() { : > "$W/log"; PATH="$W:$PATH" OC_LOG="$W/log" ansible-playbook "$ROOT/playbooks/operators.yml" -e site=A "$@" > "$W/out" 2>&1; }
run; rc=$?
check "A: 成功する" '[ $rc = 0 ]'
check "A: 5 つを適用する" '[ $(grep -c "^apply -f -" "$W/log") -ge 5 ]'
last_apply() { grep -n "^apply -f -" "$W/log" | tail -1 | cut -d: -f1; }
first_wait() { grep -n "^get csv -n" "$W/log" | head -1 | cut -d: -f1; }
check "A: 全部を適用してから待つ" '[ $(first_wait) -gt $(last_apply) ]'
check "A: 5 つとも待つ" '[ $(grep -c "^get csv -n" "$W/log") = 5 ]'
run -e operator_batch=false; rc=$?
check "1 つずつ: 適用の前に待ちが入る" '[ $rc = 0 ] && [ $(first_wait) -lt $(last_apply) ]'
[ $ng = 0 ] || tail -30 "$W/out"
exit $ng
