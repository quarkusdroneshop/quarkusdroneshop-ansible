#!/bin/bash
set -euo pipefail
# =============================================================================
# Script Name: argocd-backstage-account.sh
# Description: Developer Hub (Backstage) の Argo CD プラグインが、各サイトの Argo CD を読むための
#              「読み取り専用のアカウント」と「アクセストークン」を用意する。
#                1. Argo CD (CR openshift-gitops) に、アカウント backstage (apiKey) を足す
#                2. 権限: g, backstage, role:readonly (Application の閲覧だけ。Sync や変更はできない)
#                3. トークンを作り、secrets-rhdh.yaml の ARGOCD_TOKEN_<サイト> に書き込む
#                4. トークンで、Application の一覧が読めることを確かめる
#
#              安全のため:
#                - 既定は計画の表示だけ (APPLY=1 で実行)
#                - トークンは、画面にも、ログにも、コマンドの引数にも出さない
#                  (標準入力で渡し、ファイルに書く。確認は HTTP コードと件数だけ)
#                - 既にトークンがあるサイトは、作り直さない (ROTATE=1 で作り直す)
#                - Argo CD の admin のパスワードは、クラスターの Secret から、この端末のメモリ内だけで使う
#
# Usage:
#   ./script/argocd-backstage-account.sh               # A B C の計画の表示だけ
#   APPLY=1 ./script/argocd-backstage-account.sh       # A B C に実行
#   APPLY=1 ./script/argocd-backstage-account.sh C     # C だけ
#
#   APPLY=1           実行する
#   ROTATE=1          トークンが既にあっても、作り直す (古いトークンは、Argo CD に残る。アカウントの設定で消す)
#   TOKEN_TTL=0       トークンの有効期間 (秒)。0 は期限なし (既定)
#   SECRETS_FILE=...  書き込み先 (既定: openshift/secrets-rhdh.yaml。.gitignore 対象)
#   INSECURE=1        Argo CD の Route の証明書を検証しない (自己署名のとき)
#
#   kubeconfig は、clusters.env の SITE_<X>_KUBECONFIG、無ければ .droneshop/kubeconfig-<X> を使う。
#   対象は A B C (DH は、secrets-rhdh.yaml のユーザー名とパスワードで接続するため、対象外)。
#
# Prerequisites: oc, curl, python3。各サイトに ./droneshop.sh login --site <X> 済みであること。
# =============================================================================

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPLY="${APPLY:-0}"; ROTATE="${ROTATE:-0}"; TOKEN_TTL="${TOKEN_TTL:-0}"; INSECURE="${INSECURE:-0}"
SECRETS_FILE="${SECRETS_FILE:-$ROOT/openshift/secrets-rhdh.yaml}"
GITOPS_NS="openshift-gitops"; ARGOCD_CR="openshift-gitops"; ACCOUNT="backstage"
POLICY_LINE="g, ${ACCOUNT}, role:readonly"

for c in oc curl python3; do command -v "$c" >/dev/null 2>&1 || { echo "エラー: $c が必要です" >&2; exit 1; }; done
case "$TOKEN_TTL" in ''|*[!0-9]*) echo "エラー: TOKEN_TTL は秒 (整数) です" >&2; exit 1 ;; esac
[ -f "$SECRETS_FILE" ] || { echo "エラー: $SECRETS_FILE がありません" >&2; exit 1; }

SITES=("$@"); [ "${#SITES[@]}" -gt 0 ] || SITES=(A B C)
CURL_OPTS=(-s -m 30); [ "$INSECURE" = 1 ] && CURL_OPTS+=(-k)

kubeconfig_of() {
    local s="$1" v=""
    [ -f "$ROOT/clusters.env" ] && v="$(grep -E "^SITE_${s}_KUBECONFIG=" "$ROOT/clusters.env" | tail -1 | cut -d= -f2- | tr -d '"' || true)"
    echo "${v:-$ROOT/.droneshop/kubeconfig-$s}"
}

# secrets-rhdh.yaml の ARGOCD_TOKEN_<X> に、値が入っているか (値は、出さない)
secret_has_token() {
    python3 -I - "$SECRETS_FILE" "$1" <<'PY'
import re,sys
f,key=sys.argv[1],sys.argv[2]
for l in open(f,encoding='utf-8'):
    m=re.match(r'^\s+%s:\s*(.*?)\s*$'%re.escape(key),l)
    if m:
        v=m.group(1).strip().strip('"').strip("'")
        sys.exit(0 if v else 1)
sys.exit(1)
PY
}

# トークンを、標準入力から読み、secrets-rhdh.yaml に書く (引数にも、画面にも出さない)
write_token() {
    local key="$1"
    python3 -I -c '
import re,sys
f,key=sys.argv[1],sys.argv[2]
tok=sys.stdin.read().strip()
assert tok, "トークンが空です"
s=open(f,encoding="utf-8").read().splitlines(True)
line="  %s: \"%s\"\n"%(key,tok)
for i,l in enumerate(s):
    if re.match(r"^\s+%s:"%re.escape(key),l):
        s[i]=line; break
else:
    # ARGOCD_ の最後の行の後ろに足す。無ければ失敗する (形式が違うファイルを壊さない)
    idx=[i for i,l in enumerate(s) if re.match(r"^\s+ARGOCD_[A-Z_]+:",l)]
    if not idx: sys.exit("ARGOCD_ の行が見つかりません。手で足してください: %s"%key)
    s.insert(idx[-1]+1,line)
open(f,"w",encoding="utf-8").write("".join(s))
' "$SECRETS_FILE" "$key"
}

new_policy() { # 今の policy を渡すと、足した結果を返す (既にあれば、そのまま)
    python3 -I -c '
import sys
p=sys.stdin.read(); line=sys.argv[1]
if line in [x.strip() for x in p.splitlines()]: print(p,end="")
else: print((p.rstrip("\n")+"\n" if p.strip() else "")+line)
' "$POLICY_LINE"
}

do_site() {
    local s="$1" kc key host
    kc="$(kubeconfig_of "$s")"; key="ARGOCD_TOKEN_${s}"
    echo "==== サイト $s"
    [ -f "$kc" ] || { echo "  エラー: kubeconfig がありません ($kc)。./droneshop.sh login --site $s" >&2; return 1; }
    export KUBECONFIG="$kc"
    oc whoami >/dev/null 2>&1 || { echo "  エラー: oc login が必要です (./droneshop.sh login --site $s)" >&2; return 1; }
    source "$ROOT/script/lib/cluster-guard.sh"; cluster_guard
    oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" >/dev/null 2>&1 || { echo "  エラー: Argo CD (CR $ARGOCD_CR) がありません。先に gitops-setup が必要です" >&2; return 1; }

    local have_acct=no have_pol=no policy
    [ "$(oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" -o "jsonpath={.spec.extraConfig.accounts\.${ACCOUNT}}" 2>/dev/null)" = "apiKey" ] && have_acct=yes
    policy="$(oc get argocd "$ARGOCD_CR" -n "$GITOPS_NS" -o jsonpath='{.spec.rbac.policy}' 2>/dev/null || true)"
    printf '%s\n' "$policy" | grep -qxF -- "$POLICY_LINE" && have_pol=yes
    local have_tok=no; secret_has_token "$key" && have_tok=yes
    echo "  アカウント $ACCOUNT: $have_acct / 権限 ($POLICY_LINE): $have_pol / トークン $key: $have_tok"

    local need_token=0
    { [ "$have_tok" = no ] || [ "$ROTATE" = 1 ]; } && need_token=1
    if [ "$have_acct" = yes ] && [ "$have_pol" = yes ] && [ "$need_token" = 0 ]; then
        echo "  → 設定済みです。何もしません"; return 0
    fi
    [ "$have_acct" = yes ] && [ "$have_pol" = yes ] || echo "  計画: Argo CD に、アカウントと権限を足す"
    [ "$need_token" = 1 ] && echo "  計画: トークンを作り、$(basename "$SECRETS_FILE") の $key に書く"
    if [ "$APPLY" != 1 ]; then echo "  (計画の表示だけです。実行するには APPLY=1)"; return 0; fi

    # 1・2. アカウントと権限
    if [ "$have_acct" = no ] || [ "$have_pol" = no ]; then
        local patch
        patch="$(printf '%s' "$policy" | new_policy | python3 -I -c '
import sys,json
p=sys.stdin.read()
print(json.dumps({"spec":{"extraConfig":{"accounts.'"$ACCOUNT"'":"apiKey"},"rbac":{"policy":p}}}))')"
        oc patch argocd "$ARGOCD_CR" -n "$GITOPS_NS" --type=merge -p "$patch" >/dev/null || return 1
        echo "  → Argo CD にアカウントと権限を足しました。反映を待ちます..."
        local i ok=0
        for i in $(seq 1 24); do
            if [ "$(oc get cm argocd-cm -n "$GITOPS_NS" -o "jsonpath={.data.accounts\.${ACCOUNT}}" 2>/dev/null)" = "apiKey" ] \
               && oc get cm argocd-rbac-cm -n "$GITOPS_NS" -o 'jsonpath={.data.policy\.csv}' 2>/dev/null | grep -qxF -- "$POLICY_LINE"; then ok=1; break; fi
            sleep 5
        done
        [ "$ok" = 1 ] || { echo "  エラー: 2 分待っても、Argo CD の設定に反映されません" >&2; return 1; }
        sleep 5
    fi
    [ "$need_token" = 1 ] || return 0

    # 3. トークン (admin のセッションで、backstage のトークンを作る)
    host="$(oc get route openshift-gitops-server -n "$GITOPS_NS" -o jsonpath='{.spec.host}')"
    [ -n "$host" ] || { echo "  エラー: Argo CD の Route が見つかりません" >&2; return 1; }
    local base="https://$host" tmp session tok code
    tmp="$(mktemp)"; trap 'rm -f "$tmp"' RETURN
    # admin のパスワードは、変数にも置かず、標準入力で JSON にして curl に渡す
    code="$(oc get secret openshift-gitops-cluster -n "$GITOPS_NS" -o 'jsonpath={.data.admin\.password}' 2>/dev/null | base64 -d \
        | python3 -I -c 'import sys,json;print(json.dumps({"username":"admin","password":sys.stdin.read()}))' \
        | curl "${CURL_OPTS[@]}" -o "$tmp" -w '%{http_code}' -H 'Content-Type: application/json' --data @- "$base/api/v1/session")"
    [ "$code" = 200 ] || { echo "  エラー: admin のログインに失敗しました (HTTP $code)。admin が無効 (disableAdmin) か、Secret が違います" >&2; return 1; }
    session="$(python3 -I -c 'import sys,json;print(json.load(open(sys.argv[1]))["token"])' "$tmp")"
    code=""
    local i
    for i in 1 2 3 4 5 6; do
        # Authorization ヘッダーは、設定ファイル経由で渡す (引数に出さない)
        code="$(printf 'header = "Authorization: Bearer %s"\n' "$session" \
            | curl "${CURL_OPTS[@]}" -K - -o "$tmp" -w '%{http_code}' -H 'Content-Type: application/json' \
                   --data "{\"expiresIn\":${TOKEN_TTL}}" "$base/api/v1/account/${ACCOUNT}/token")"
        [ "$code" = 200 ] && break
        sleep 5
    done
    [ "$code" = 200 ] || { echo "  エラー: トークンを作れませんでした (HTTP $code)" >&2; return 1; }
    python3 -I -c 'import sys,json;sys.stdout.write(json.load(open(sys.argv[1]))["token"])' "$tmp" | write_token "$key" \
        || { echo "  エラー: $SECRETS_FILE に書けませんでした" >&2; return 1; }
    echo "  → トークンを $key に書きました (値は表示しません)"

    # 4. 確認: backstage のトークンで、Application の一覧が読めること
    local tok_code n
    tok_code="$(python3 -I - "$SECRETS_FILE" "$key" <<'PY' | { read -r t; printf 'header = "Authorization: Bearer %s"\n' "$t" | curl "${CURL_OPTS[@]}" -K - -o "$tmp" -w '%{http_code}' "$base/api/v1/applications"; }
import re,sys
for l in open(sys.argv[1],encoding='utf-8'):
    m=re.match(r'^\s+%s:\s*"?(.*?)"?\s*$'%re.escape(sys.argv[2]),l)
    if m: print(m.group(1)); break
PY
)"
    n="$(python3 -I -c 'import sys,json
try: print(len(json.load(open(sys.argv[1])).get("items") or []))
except Exception: print("?")' "$tmp")"
    if [ "$tok_code" = 200 ]; then echo "  → 確認: トークンで Application を読めました (HTTP 200、${n} 件)"
    else echo "  エラー: トークンで Application を読めません (HTTP $tok_code)" >&2; return 1; fi
}

rc=0
for s in "${SITES[@]}"; do
    case "$s" in A|B|C) ;; *) echo "エラー: 対象は A B C です ($s)" >&2; rc=1; continue ;; esac
    ( do_site "$s" ) || rc=1
done
[ "$APPLY" = 1 ] && echo && echo "次の手順: ConfigMap (app-config / dynamic-plugins) と Secret を適用し、Developer Hub を再起動する。"
exit "$rc"
