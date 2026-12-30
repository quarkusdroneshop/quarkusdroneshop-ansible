#!/usr/bin/env bash
# gitops apply が、datamesh-console の権限を用意してから Application を登録することを、偽の oc で試す。クラスタには接続しない。
#   使い方: ./tests/test_gitops_console_rbac.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
eval "$(sed -n '/^wait_argocd_rbac() {/,/^}/p;/^apply() {/,/^}/p' "$ROOT/script/gitops.sh")"
GITOPS_NS=openshift-gitops; ARGOCD_CR=openshift-gitops; GREEN=; YELLOW=; RESET=
printf 'metadata:\n  name: datamesh-console\n' > "$W/app.yaml"; APPS=("$W/app.yaml")
install_operator() { :; }; ensure_argocd_admin() { :; }
sleep() { echo sleep >> "$W/log"; }
oc() { echo "$*" >> "$W/log"
    case "$1 $2" in
        "auth can-i") echo "$*" | grep -q 'openshift-gitops:openshift-gitops-argocd-application-controller' && [ "$(grep -c '^auth' "$W/log")" -ge "$ALLOW_AT" ] ;;
        "get application.argoproj.io") return 1 ;;
        "apply -f") cat >/dev/null ;;
    esac; }
line() { grep -n "$1" "$W/log" | tail -1 | cut -d: -f1; }
ALLOW_AT=3; : > "$W/log"; o="$(apply)"
check "権限を付けてから、登録する" test "$(line '^label ns datamesh-console')" -lt "$(line '^apply -f')"
check "権限ができるまで待ってから、登録する" test "$(line '^auth can-i')" -lt "$(line '^apply -f')"
check "できるまで、繰り返す" test "$(grep -c '^auth can-i' "$W/log")" = 3
ALLOW_AT=999; ARGOCD_RBAC_WAIT=6; : > "$W/log"; o="$(apply)"; rc=$?
check "上限を超えたら、警告して登録する" bash -c "[ $rc = 0 ] && grep -q '確認できません' <<<\"\$1\" && grep -q '^apply -f' '$W/log'" _ "$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
