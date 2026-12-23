#!/bin/bash
# プロビジョニングに足した Argo CD の導入 (gitops.sh setup / setup-down、ocpdeploy.sh の Application 作成、
# droneshop.sh のステージ順、Ansible 側のテンプレート) を、実クラスターなしで確かめる。
# 偽の oc を使い、呼ばれたコマンドと、状態の変化を見る。
#
#   使い方: ./tests/test_gitops_provision.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  OK   $1"; }
ng()   { FAIL=$((FAIL+1)); echo "  NG   $1"; }
check() { # check <説明> <条件コマンド...>
    local msg="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$msg"; else ng "$msg"; fi
}
has()   { grep -q -- "$2" "$1"; }
hasnt() { ! grep -q -- "$2" "$1"; }

# ---- 偽の oc -------------------------------------------------------------------------------
mkdir -p "$WORK/bin"
cat > "$WORK/bin/oc" <<'EOF'
#!/bin/bash
# 状態は $ST のファイルで持つ。呼ばれたコマンドは $ST/calls に残す
echo "$*" >> "$ST/calls"
a="$*"
case "$a" in
  "get crd applications.argoproj.io"*)  [ -f "$ST/crd" ] ;;
  "apply -f "*openshift-gitops.yaml*)   touch "$ST/crd" "$ST/ns-openshift-gitops" "$ST/argocd" ;;
  "get argocd "*"jsonpath={.spec.rbac.policy}"*) cat "$ST/argocd-policy" 2>/dev/null; true ;;
  "get argocd "*"jsonpath={.spec.rbac.scopes}"*) cat "$ST/argocd-scopes" 2>/dev/null; true ;;
  "get argocd "*)                       [ -f "$ST/argocd" ] ;;
  "patch argocd "*)                     python3 -I -c 'import sys,json;r=json.loads(sys.argv[1])["spec"]["rbac"];open(sys.argv[2]+"/argocd-policy","w").write(r["policy"]);open(sys.argv[2]+"/argocd-scopes","w").write(r["scopes"])' "${@: -1}" "$ST" ;;
  "apply -f "*)                         : ;;
  "rollout status"*)                    : ;;
  "get ns "*"-o jsonpath"*)             cat "$ST/label-$3" 2>/dev/null; true ;;
  "get ns "*)                           [ -f "$ST/ns-$3" ] ;;
  "label ns "*)                         echo "openshift-gitops" > "$ST/label-$3" ;;
  "get role "*)                         [ -f "$ST/role" ] ;;
  "get application.argoproj.io "*)      [ -f "$ST/app-$3" ] ;;
  "delete application.argoproj.io "*)   rm -f "$ST/app-$3" ;;
  *) echo "偽の oc: 想定外の呼び出し: $a" >&2; exit 99 ;;
esac
EOF
chmod +x "$WORK/bin/oc"

# ---- 偽のワークスペース (アプリのリポジトリ) ---------------------------------------------------
mkws() {
    local d="$WORK/ws"; rm -rf "$d"
    for r in quarkusdroneshop-web quarkusdroneshop-counter quarkusdroneshop-homeoffice quarkusdroneshop-customermocker; do mkdir -p "$d/$r/argocd"; done
    echo "kind: Role" > "$d/quarkusdroneshop-web/argocd/rbac.yaml"
    printf 'kind: Application\nmetadata:\n  name: quarkusdroneshop-web\n' > "$d/quarkusdroneshop-web/argocd/application.yaml"
    printf 'kind: Application\nmetadata:\n  name: quarkusdroneshop-homeoffice-backend\n' > "$d/quarkusdroneshop-homeoffice/argocd/application.yaml"
    rmdir "$d/quarkusdroneshop-customermocker/argocd"
    echo "$d"
}
run_gitops() { # run_gitops <状態ディレクトリ> <引数...>
    local st="$1"; shift
    ST="$st" ARGOCD_WAIT_TRIES=1 PATH="$WORK/bin:$PATH" WORKSPACE_DIR="$WORK/ws" "$ROOT/script/gitops.sh" "$@"
}

echo "== gitops.sh setup: 新しいクラスター (Operator は、Ansible の operators ステージで入れ済み)"
ST1="$WORK/s1"; mkdir -p "$ST1"; touch "$ST1/crd" "$ST1/ns-openshift-gitops" "$ST1/argocd" "$ST1/ns-quarkusdroneshop-demo" "$ST1/role"; mkws >/dev/null
run_gitops "$ST1" setup >"$WORK/o1" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "Operator は、シェルでは入れない (Ansible の operators ステージ)" hasnt "$ST1/calls" "openshift-gitops.yaml"
check "Namespace にラベルを付けた" has "$ST1/calls" "label ns quarkusdroneshop-demo argocd.argoproj.io/managed-by=openshift-gitops"
check "品質ゲートの RBAC を適用した" has "$ST1/calls" "quarkusdroneshop-web/argocd/rbac.yaml"

echo "== gitops.sh setup: 導入済み (2 回目)"
ST2="$WORK/s2"; mkdir -p "$ST2"; touch "$ST2/crd" "$ST2/ns-quarkusdroneshop-demo" "$ST2/role"; echo openshift-gitops > "$ST2/label-quarkusdroneshop-demo"
run_gitops "$ST2" setup >"$WORK/o2" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "Operator を、再度は入れない" hasnt "$ST2/calls" "openshift-gitops.yaml"
check "ラベルを、付け直さない" hasnt "$ST2/calls" "label ns"
check "RBAC は、毎回適用する (冪等)" has "$ST2/calls" "rbac.yaml"

echo "== gitops.sh setup: Namespace が無い"
ST3="$WORK/s3"; mkdir -p "$ST3"; touch "$ST3/crd"
run_gitops "$ST3" setup >"$WORK/o3" 2>&1; rc=$?
check "失敗する (終了コード 0 ではない)" test "$rc" != 0
check "原因 (platform が先) を表示する" has "$WORK/o3" "platform"
check "ラベルは付けない" hasnt "$ST3/calls" "label ns"

echo "== gitops.sh setup: RBAC が見つからない"
ST4="$WORK/s4"; mkdir -p "$ST4"; touch "$ST4/crd" "$ST4/ns-quarkusdroneshop-demo" "$ST4/role"; echo openshift-gitops > "$ST4/label-quarkusdroneshop-demo"
rm -f "$WORK/ws/quarkusdroneshop-web/argocd/rbac.yaml"
run_gitops "$ST4" setup >"$WORK/o4" 2>&1; rc=$?
check "警告を出して、終了コード 0" test "$rc" = 0
check "警告の文面がある" has "$WORK/o4" "見つかりません"

echo "== gitops.sh setup: Argo CD の管理者 (画面に入ったとき Application が見える)"
check "新しいクラスター: 管理者 admin を足した" has "$ST1/argocd-policy" "g, admin, role:admin"
check "新しいクラスター: Operator の標準の権限 (cluster-admins) を残した" has "$ST1/argocd-policy" "g, cluster-admins, role:admin"
check "新しいクラスター: scopes に email がある" has "$ST1/argocd-scopes" "email"
ST9="$WORK/s9"; mkdir -p "$ST9"; touch "$ST9/crd" "$ST9/argocd" "$ST9/ns-quarkusdroneshop-demo" "$ST9/role"; echo openshift-gitops > "$ST9/label-quarkusdroneshop-demo"
printf 'g, system:cluster-admins, role:admin\ng, backstage, role:readonly\n' > "$ST9/argocd-policy"; printf '[groups]' > "$ST9/argocd-scopes"
run_gitops "$ST9" setup >/dev/null 2>&1
check "既存の権限: 管理者を足した" has "$ST9/argocd-policy" "g, admin, role:admin"
check "既存の権限: backstage の読み取り権限を残した" has "$ST9/argocd-policy" "g, backstage, role:readonly"
check "既存の権限: system:cluster-admins を残した" has "$ST9/argocd-policy" "g, system:cluster-admins, role:admin"
: > "$ST9/calls"; run_gitops "$ST9" setup >/dev/null 2>&1
check "2 回目: 再度は、更新しない (冪等)" hasnt "$ST9/calls" "patch argocd"
check "admin の行は、1 行だけ" test "$(grep -c '^g, admin, role:admin$' "$ST9/argocd-policy")" = 1
ST10="$WORK/s10"; mkdir -p "$ST10"; touch "$ST10/crd" "$ST10/argocd" "$ST10/ns-quarkusdroneshop-demo" "$ST10/role"; echo openshift-gitops > "$ST10/label-quarkusdroneshop-demo"
ARGOCD_ADMIN_USER=alice run_gitops "$ST10" setup >/dev/null 2>&1
check "ARGOCD_ADMIN_USER で、ユーザー名を変えられる" has "$ST10/argocd-policy" "g, alice, role:admin"
ST11="$WORK/s11"; mkdir -p "$ST11"; touch "$ST11/crd" "$ST11/ns-quarkusdroneshop-demo" "$ST11/role"; echo openshift-gitops > "$ST11/label-quarkusdroneshop-demo"
run_gitops "$ST11" setup >"$WORK/o11" 2>&1; rc=$?
check "Argo CD の CR が無いとき: 警告だけで、失敗しない" test "$rc" = 0
check "Argo CD の CR が無いとき: 警告の文面がある" has "$WORK/o11" "まだありません"

echo "== gitops.sh setup-down"
mkws >/dev/null
ST5="$WORK/s5"; mkdir -p "$ST5"; touch "$ST5/crd" "$ST5/app-quarkusdroneshop-web" "$ST5/app-quarkusdroneshop-homeoffice-backend"
ST="$ST5" ARGOCD_WAIT_TRIES=1 PATH="$WORK/bin:$PATH" WORKSPACE_DIR="$WORK/ws" GITOPS_APPS="web homeofficebackend customermocker" "$ROOT/script/gitops.sh" setup-down >"$WORK/o5" 2>&1; rc=$?
check "終了コード 0" test "$rc" = 0
check "web の Application を消した" test ! -f "$ST5/app-quarkusdroneshop-web"
check "homeofficebackend は、homeoffice リポジトリの名前で消した" test ! -f "$ST5/app-quarkusdroneshop-homeoffice-backend"
check "Operator には触れない" hasnt "$ST5/calls" "openshift-gitops-operator"
ST6="$WORK/s6"; mkdir -p "$ST6"
ST="$ST6" PATH="$WORK/bin:$PATH" WORKSPACE_DIR="$WORK/ws" GITOPS_APPS="web" "$ROOT/script/gitops.sh" setup-down >/dev/null 2>&1
check "Argo CD が無いクラスターでは、何もしない" test "$?" = 0

echo "== ocpdeploy.sh: Application の作成 (関数を取り出して試す)"
FN="$WORK/fn.sh"
awk '/^    _argocd_application_apply\(\) \{/{p=1} p{print} p&&/^    \}$/{exit}' "$ROOT/script/ocpdeploy.sh" > "$FN"
check "関数が取り出せた" test -s "$FN"
mkws >/dev/null
mkdir -p "$WORK/repo/quarkusdroneshop-ansible"; REPO="$WORK/repo/quarkusdroneshop-ansible"
for r in quarkusdroneshop-web quarkusdroneshop-homeoffice quarkusdroneshop-customermocker; do
    rm -rf "$WORK/repo/$r"; cp -R "$WORK/ws/$r" "$WORK/repo/$r"
done
callapp() { # callapp <状態ディレクトリ> <app>
    ST="$1" PATH="$WORK/bin:$PATH" REPO_ROOT="$REPO" YELLOW="" RESET="" bash -c "source '$FN'; _argocd_application_apply $2" 2>&1
}
ST7="$WORK/s7"; mkdir -p "$ST7"; touch "$ST7/crd"
out="$(callapp "$ST7" web)"
check "web: Application を作った" has "$ST7/calls" "apply -f $REPO/../quarkusdroneshop-web/argocd/application.yaml"
touch "$ST7/app-quarkusdroneshop-web"; : > "$ST7/calls"
out="$(callapp "$ST7" web)"
check "web: 既にあれば、変更しない" hasnt "$ST7/calls" "apply -f"
: > "$ST7/calls"; callapp "$ST7" homeofficebackend >/dev/null
check "homeofficebackend: homeoffice リポジトリの Application を使う" has "$ST7/calls" "quarkusdroneshop-homeoffice/argocd/application.yaml"
: > "$ST7/calls"; callapp "$ST7" customermocker >/dev/null
check "customermocker: ファイルが無ければ、何もしない" test ! -s "$ST7/calls"
ST8="$WORK/s8"; mkdir -p "$ST8"
out="$(callapp "$ST8" web)"
check "Argo CD が無いとき: 警告だけで、失敗しない" has <(echo "$out") "gitops-setup"
check "Argo CD が無いとき: Application を作らない" hasnt "$ST8/calls" "apply -f"

echo "== droneshop.sh: ステージの順序"
stages="$("$ROOT/droneshop.sh" stages 2>&1)"
up="$(echo "$stages" | sed -n 's/^up: *//p')"; down="$(echo "$stages" | sed -n 's/^down: *//p')"
pos() { echo "$1" | tr ' ' '\n' | grep -n -x "$2" | cut -d: -f1; }
check "up: gitops-setup は config の後" test "$(pos "$up" gitops-setup)" -gt "$(pos "$up" config)"
check "up: gitops-setup は cicd の前 (Application が先に要る)" test "$(pos "$up" gitops-setup)" -lt "$(pos "$up" cicd)"
check "up: DH 用の gitops は、そのまま残っている" test -n "$(pos "$up" gitops)"
check "down: gitops-setup-down は cicd-down の前" test "$(pos "$down" gitops-setup-down)" -lt "$(pos "$down" cicd-down)"
check "redeploy apps にも gitops-setup がある" grep -q 'run_plan "config:A,B,C gitops-setup:A,B,C cicd:A,B,C"' "$ROOT/droneshop.sh"

echo "== マニフェストと Ansible の突き合わせ"
python3 - "$ROOT" >"$WORK/yaml.out" 2>&1 <<'PY'
import sys,yaml
r=sys.argv[1]
a=yaml.safe_load(open(f"{r}/openshift/openshift-gitops.yaml"))
b=yaml.safe_load(open(f"{r}/templates/openshift-gitops-sub.yaml.j2"))
assert a==b,(a,b)
assert a["spec"]["channel"]=="latest" and a["spec"]["installPlanApproval"]=="Automatic"
print("same")
PY
check "Operator のマニフェストと Ansible のテンプレートが同じ" has "$WORK/yaml.out" "same"
check "Ansible のタスクを main.yml が読み込む" grep -q "gitops-install.yml" "$ROOT/tasks/main.yml"
check "品質ゲートの RBAC は、8 つのリポジトリで同一" test "$(cd "$ROOT/.." && md5 -q quarkusdroneshop-*/argocd/rbac.yaml 2>/dev/null | sort -u | wc -l | tr -d ' ')" = 1

echo
echo "結果: ${PASS} 件 OK / ${FAIL} 件 NG"
[ "$FAIL" = 0 ]
