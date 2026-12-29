#!/usr/bin/env bash
# =============================================================================
# secrets.sh — クラスターが変わっても、必要な Secret を自動で用意する
#
#   ./script/secrets.sh check [opts]    読み取りのみ。あるか・キーが揃っているかを、名前だけで表示する
#   ./script/secrets.sh apply [opts]    足りないものだけを作る (既にあるものは、上書きしない)
#
# 区分:
#   導出   クラスターから読んで作る (サービスアカウントのトークン、Keycloak のクライアントシークレットなど)
#   外部   人が 1 回だけ用意する値。.droneshop/secrets.env (リポジトリの外、権限 600) から読む。
#          無いときは、警告して飛ばす (Deployment 側は optional: true なので、起動はできる)
#
# オプション:
#   --site A,B,C,DH      対象サイトを絞る (その Secret を置くサイトで判定)
#   --only name,...      Secret 名で絞る
#   --rotate name,...    指定した Secret を、作り直す (導出は新しいトークン/シークレットを取り直す)
#   -n, --dry-run        書き込みをせず、何をするかだけ表示する (読み取りはする)
#
# 環境変数:
#   SITE_KUBECONFIG_<A|B|C|DH>  サイトの kubeconfig (既定: .droneshop/kubeconfig-<SITE>)
#   SECRETS_ENV                 外部の値のファイル (既定: .droneshop/secrets.env)
#   NO_RESTART=1                apply で ai-agent-platform の Secret を作っても、orchestrator を再起動しない
#
# secrets.env のキー (値は、ご自身で入れる。このスクリプトは、値を表示しない):
#   CODING_GITHUB_TOKEN   Coding Agent が PR を作る GitHub の fine-grained トークン
#   CODING_ANTHROPIC_KEY  Coding Agent を Claude で動かすときの API キー (外部 LLM に送る点に注意: ADR-0006/0007)
#
# 方針:
#   - 値は、画面にもログにも出さない。出すのは、名前とキー名と、有無だけ。
#   - 値は、コマンドラインに渡さない (一時ファイル経由。終了時に削除)。
#   - 既存の Secret は、--rotate を付けない限り、変更しない。
# =============================================================================
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${DRONESHOP_STATE_DIR:-$ROOT_DIR/.droneshop}"
SECRETS_ENV="${SECRETS_ENV:-$STATE_DIR/secrets.env}"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/demo-ns.sh"   # demo_ns_of (A・B・C の Namespace。サービスアカウントを作る場所)

AGENT_NS="ai-agent-platform"           # DH の AI Agent Platform
CONSOLE_NS="datamesh-console"
CICD_NS="quarkusdroneshop-cicd"
KC_NS="keycloak"
KC_REALM="sso"                         # A/B/C の Keycloak のレルム (Trino 用クライアントがある)
TRINO_CLIENT="datamesh-console-trino"

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
say()  { printf '%s\n' "${BLUE}$*${RESET}"; }
ok()   { printf '%s\n' "${GREEN}$*${RESET}"; }
warn() { printf '%s\n' "${YELLOW}$*${RESET}" >&2; }
die()  { printf '%s\n' "${RED}ERROR: $*${RESET}" >&2; exit 1; }

# ---------------------------------------------------------------- 引数
MODE="${1:-}"; [ $# -gt 0 ] && shift
OPT_SITES=""; OPT_ONLY=""; OPT_ROTATE=""; DRY_RUN=0
while [ $# -gt 0 ]; do
    case "$1" in
        --site)    OPT_SITES="$(echo "${2:-}" | tr ',' ' ' | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
        --only)    OPT_ONLY="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --rotate)  OPT_ROTATE="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -h|--help) sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "不明なオプション: $1" ;;
    esac
done
case "$MODE" in check|apply) ;; *) die "使い方: secrets.sh check|apply [--site A,B,C,DH] [--only name] [--rotate name] [--dry-run]" ;; esac
command -v oc >/dev/null || die "oc が必要です"
command -v python3 >/dev/null || die "python3 が必要です"

# 外部の値 (secrets.env)。権限が緩いときは、警告する
if [ -f "$SECRETS_ENV" ]; then
    perm="$(stat -f '%Lp' "$SECRETS_ENV" 2>/dev/null || stat -c '%a' "$SECRETS_ENV" 2>/dev/null || echo '?')"
    [ "$perm" = "600" ] || warn "注意: $SECRETS_ENV の権限が $perm です (600 を推奨: chmod 600)"
    set -a; . "$SECRETS_ENV"; set +a
fi

TMP="$(mktemp -d)"; chmod 700 "$TMP"; trap 'rm -rf "$TMP"' EXIT

in_list() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
# single (1 クラスタ構成) は、どのサイトも A の接続情報を使う。B・C・DH の kubeconfig は droneshop.sh が A から写すが、
# dry-run では写さないので、前のクラスタの接続情報が残っていることがある
kc()  { local s="$1"; [ "${TOPOLOGY:-multi}" != single ] || s=A; local v="SITE_KUBECONFIG_$s"; echo "${!v:-$STATE_DIR/kubeconfig-$s}"; }
O()   { local s="$1"; shift; KUBECONFIG="$(kc "$s")" oc "$@"; }
lower() { case "$1" in A) echo asite ;; B) echo bsite ;; C) echo csite ;; esac; }

# 読み取り: Secret のキー名 (カンマ区切り)。無ければ return 1。値は読まない/出さない
secret_keys() {
    local site="$1" ns="$2" name="$3" out
    out="$(O "$site" get secret "$name" -n "$ns" -o json 2>/dev/null)" || return 1
    printf '%s' "$out" | python3 -c 'import sys,json; print(",".join(sorted((json.load(sys.stdin).get("data") or {}).keys())))'
}
ns_exists() { O "$1" get ns "$2" >/dev/null 2>&1; }
reachable() { O "$1" whoami >/dev/null 2>&1; }

# ---------------------------------------------------------------- 書き込み (dry-run では実行しない)
# put_secret <site> <ns> <name> key=file ... : 一時ファイルから Secret を作る/更新する
put_secret() {
    local site="$1" ns="$2" name="$3"; shift 3
    local args=() kv
    for kv in "$@"; do args+=("--from-file=$kv"); done
    if [ "$DRY_RUN" = 1 ]; then printf '    [dry-run] (%s) %s/%s を作成 (キー: %s)\n' "$site" "$ns" "$name" "$(printf '%s ' "$@" | sed 's/=[^ ]*//g')"; return 0; fi
    ns_exists "$site" "$ns" || { warn "    $site: namespace $ns がありません (先に、その段階を実行してください)"; return 2; }
    O "$site" create secret generic "$name" -n "$ns" "${args[@]}" --dry-run=client -o yaml | O "$site" apply -f - >/dev/null
}

# ---------------------------------------------------------------- 導出: サイトのサービスアカウントとトークン
sa_name() { case "$1" in mm2) echo ai-agent-mm2-operator ;; view) echo ai-agent-k8s-viewer ;; db) echo ai-agent-db-reader ;; esac; }

ensure_site_sa() { # <site> <type> : サービスアカウントと、namespace 内だけの権限を作る
    local site="$1" type="$2" sa; sa="$(sa_name "$type")"
    local SITE_NS; SITE_NS="$(demo_ns_of "$site")"
    if [ "$DRY_RUN" = 1 ]; then printf '    [dry-run] (%s) ServiceAccount/%s と、権限 (%s) を作成\n' "$site" "$sa" "$type"; return 0; fi
    O "$site" create serviceaccount "$sa" -n "$SITE_NS" --dry-run=client -o yaml | O "$site" apply -f - >/dev/null
    case "$type" in
        mm2) cat <<EOF ;;
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: $sa, namespace: $SITE_NS}
rules:
  - {apiGroups: ["kafka.strimzi.io"], resources: [kafkatopics, kafkamirrormaker2s], verbs: [get, list, watch, create, update, patch]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: $sa, namespace: $SITE_NS}
subjects: [{kind: ServiceAccount, name: $sa, namespace: $SITE_NS}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: $sa}
EOF
        db) cat <<EOF ;;
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: $sa, namespace: $SITE_NS}
rules:
  - {apiGroups: [""], resources: [pods], verbs: [get, list]}
  - {apiGroups: [""], resources: [pods/exec], verbs: [get, create]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: $sa, namespace: $SITE_NS}
subjects: [{kind: ServiceAccount, name: $sa, namespace: $SITE_NS}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: $sa}
EOF
        view) cat <<EOF ;;
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: $sa, namespace: $SITE_NS}
subjects: [{kind: ServiceAccount, name: $sa, namespace: $SITE_NS}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: view}
EOF
    esac | O "$site" apply -f - >/dev/null
}

site_token_to_file() { # <site> <type> <file> : 長期トークンを作り (あれば再利用)、ファイルに書く。値は出さない
    local site="$1" type="$2" file="$3" sa tn i t cur; sa="$(sa_name "$type")"; tn="${sa}-longlived-token"
    local SITE_NS; SITE_NS="$(demo_ns_of "$site")"
    # 既にこのサービスアカウント用のトークン Secret があれば、名前が違っても、それを使う (増やさない)
    cur="$(O "$site" get secret -n "$SITE_NS" -o json 2>/dev/null | python3 -c '
import sys, json
sa = sys.argv[1]
for i in json.load(sys.stdin).get("items", []):
    if i.get("type") == "kubernetes.io/service-account-token" and (i["metadata"].get("annotations") or {}).get("kubernetes.io/service-account.name") == sa:
        print(i["metadata"]["name"]); break
' "$sa" 2>/dev/null || true)"
    [ -n "$cur" ] && tn="$cur"
    if [ -n "$OPT_ROTATE" ]; then O "$site" delete secret "$tn" -n "$SITE_NS" --ignore-not-found >/dev/null; tn="${sa}-longlived-token"; fi
    O "$site" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $tn
  namespace: $SITE_NS
  annotations: {kubernetes.io/service-account.name: $sa}
type: kubernetes.io/service-account-token
EOF
    for i in 1 2 3 4 5 6 7 8 9 10; do
        t="$(O "$site" get secret "$tn" -n "$SITE_NS" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)"
        [ -n "$t" ] && break; sleep 2
    done
    [ -n "$t" ] || return 1
    printf '%s' "$t" > "$file"
}

make_sa_secret() { # <letter> <type>  (DH の ai-agent-platform に <site>-<kind>-token を作る)
    local letter="$1" type="$2" name="$3" f
    ensure_site_sa "$letter" "$type" || return 1
    if [ "$DRY_RUN" = 1 ]; then
        if [ "$type" = db ]; then put_secret DH "$AGENT_NS" "$name" token=x; else put_secret DH "$AGENT_NS" "$name" token=x api-server=x; fi
        return 0
    fi
    f="$TMP/$name.token"; site_token_to_file "$letter" "$type" "$f" || { warn "    $letter: トークンの取得に失敗"; return 1; }
    local args=("token=$f")
    if [ "$type" != "db" ]; then
        O "$letter" whoami --show-server > "$TMP/$name.api" 2>/dev/null || return 1
        printf '%s' "$(cat "$TMP/$name.api")" > "$TMP/$name.api"
        args+=("api-server=$TMP/$name.api")
    fi
    put_secret DH "$AGENT_NS" "$name" "${args[@]}"
}

# ---------------------------------------------------------------- 導出: 承認フローの送信先 (A/B/C の CI/CD)
make_approval_endpoint() { # <letter>
    local letter="$1" host
    host="$(O DH get route datamesh-console -n "$CONSOLE_NS" -o jsonpath='{.spec.host}' 2>/dev/null)"
    # dry-run では、console ステージがまだ Route を作っていない。失敗にせず、実行時に作られることを示す
    if [ -z "$host" ] && [ "$DRY_RUN" = 1 ]; then put_secret "$letter" "$CICD_NS" approval-flow-endpoint url=x token=x; say "    (dry-run) Console の Route は、console ステージで作られるため、ここでは判定しません"; return 0; fi
    [ -n "$host" ] || { warn "    DH に Console の Route がありません (console ステージの後に実行してください)"; return 2; }
    if [ "$DRY_RUN" = 1 ]; then put_secret "$letter" "$CICD_NS" approval-flow-endpoint url=x token=x; return 0; fi
    O DH get secret datamesh-console-apps -n "$CONSOLE_NS" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d > "$TMP/apps.token"
    [ -s "$TMP/apps.token" ] || { warn "    DH に datamesh-console-apps がありません (console ステージの後に実行してください)"; return 2; }
    printf 'https://%s/api/watch/api-change' "$host" > "$TMP/approval.url"
    put_secret "$letter" "$CICD_NS" approval-flow-endpoint "url=$TMP/approval.url" "token=$TMP/apps.token"
}

# ---------------------------------------------------------------- 導出: Console の Trino 用クライアントシークレット (A,B,C の Keycloak から)
# Console が Trino を読むためのクライアント (サービスアカウントのみ)。新しいクラスターには無いので作る。
# aud に trino-coordinator を加える (dataproducts-om-trino-client.sh と同じ)
kc_create_trino_client() { # <host>  (管理者トークンは $TMP/kc.hdr)
    local base="https://$1/admin/realms/$KC_REALM" code
    code="$(curl -sk -K "$TMP/kc.hdr" -o /dev/null -w '%{http_code}' -X POST "$base/clients" -H 'Content-Type: application/json' \
        -d "{\"clientId\":\"$TRINO_CLIENT\",\"protocol\":\"openid-connect\",\"publicClient\":false,\"serviceAccountsEnabled\":true,\"standardFlowEnabled\":false,\"directAccessGrantsEnabled\":false,\"protocolMappers\":[{\"name\":\"aud-trino-coordinator\",\"protocol\":\"openid-connect\",\"protocolMapper\":\"oidc-audience-mapper\",\"config\":{\"included.client.audience\":\"trino-coordinator\",\"access.token.claim\":\"true\",\"id.token.claim\":\"false\"}}]}")"
    [ "$code" = 201 ] || { warn "    クライアント $TRINO_CLIENT を作れません (HTTP $code)"; return 1; }
    echo "    クライアント $TRINO_CLIENT を作成しました ($KC_REALM)"
}
kc_client_secret() { # <letter> <outfile> : そのサイトの Keycloak から、クライアントシークレットを取る
    local s="$1" out="$2" host user tok id
    host="$(O "$s" get route keycloak -n "$KC_NS" -o jsonpath='{.spec.host}' 2>/dev/null)"; [ -n "$host" ] || return 1
    user="$(O "$s" get secret keycloak-initial-admin -n "$KC_NS" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d)"
    O "$s" get secret keycloak-initial-admin -n "$KC_NS" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d > "$TMP/kc.pw"
    [ -n "$user" ] && [ -s "$TMP/kc.pw" ] || return 1
    python3 - "$user" "$TMP/kc.pw" > "$TMP/kc.form" <<'PY'
import sys, urllib.parse
print(urllib.parse.urlencode({"grant_type": "password", "client_id": "admin-cli", "username": sys.argv[1], "password": open(sys.argv[2]).read()}), end="")
PY
    curl -sk -X POST "https://$host/realms/master/protocol/openid-connect/token" --data @"$TMP/kc.form" -o "$TMP/kc.tok.json" || return 1
    python3 -c 'import sys,json; print(json.load(open(sys.argv[1])).get("access_token",""), end="")' "$TMP/kc.tok.json" > "$TMP/kc.tok"
    [ -s "$TMP/kc.tok" ] || return 1
    printf 'header = "Authorization: Bearer %s"\n' "$(cat "$TMP/kc.tok")" > "$TMP/kc.hdr"; chmod 600 "$TMP/kc.hdr"
    curl -sk -K "$TMP/kc.hdr" "https://$host/admin/realms/$KC_REALM/clients?clientId=$TRINO_CLIENT" -o "$TMP/kc.cl.json" || return 1
    id="$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d[0]["id"] if d else "", end="")' "$TMP/kc.cl.json" 2>/dev/null)"
    if [ -z "$id" ]; then
        kc_create_trino_client "$host" || return 1
        curl -sk -K "$TMP/kc.hdr" "https://$host/admin/realms/$KC_REALM/clients?clientId=$TRINO_CLIENT" -o "$TMP/kc.cl.json" || return 1
        id="$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d[0]["id"] if d else "", end="")' "$TMP/kc.cl.json" 2>/dev/null)"
    fi
    [ -n "$id" ] || return 1
    curl -sk -K "$TMP/kc.hdr" "https://$host/admin/realms/$KC_REALM/clients/$id/client-secret" -o "$TMP/kc.sec.json" || return 1
    python3 -c 'import sys,json; print(json.load(open(sys.argv[1])).get("value",""), end="")' "$TMP/kc.sec.json" > "$out"
    [ -s "$out" ]
}
make_trino_auth() {
    local s parts=""
    if [ "$DRY_RUN" = 1 ]; then put_secret DH "$CONSOLE_NS" datamesh-console-trino-auth TRINO_CLIENT_SECRET=x; return 0; fi
    for s in A B C; do
        kc_client_secret "$s" "$TMP/trino.$s" || { warn "    $s: Keycloak ($KC_REALM/$TRINO_CLIENT) からクライアントシークレットを取れません"; return 1; }
        parts="${parts:+$parts,}$(cat "$TMP/trino.$s")"
    done
    printf '%s' "$parts" > "$TMP/trino.all"
    put_secret DH "$CONSOLE_NS" datamesh-console-trino-auth "TRINO_CLIENT_SECRET=$TMP/trino.all"
}

# ---------------------------------------------------------------- 外部: secrets.env から
make_external() { # <name> <ns> <key> <ENVVAR>
    local name="$1" ns="$2" key="$3" var="$4"
    if [ -z "${!var:-}" ]; then warn "    外部の値 $var が未設定です (secrets.env)。飛ばします"; return 3; fi
    if [ "$DRY_RUN" = 1 ]; then put_secret DH "$ns" "$name" "$key=x"; return 0; fi
    printf '%s' "${!var}" > "$TMP/ext.$name"
    put_secret DH "$ns" "$name" "$key=$TMP/ext.$name"
}

# ---------------------------------------------------------------- カタログ: 区分|置く場所|namespace|名前|必須キー|処理|引数
catalog() {
    local l letter
    for letter in A B C; do
        l="$(lower "$letter")"
        # 1 クラスタ構成は MirrorMaker2 を使わないので、MM2 のトークンは作らない
        [ "${TOPOLOGY:-multi}" = single ] || echo "導出|DH|$AGENT_NS|$l-mm2-pause-token|api-server,token|sa|$letter:mm2"
        echo "導出|DH|$AGENT_NS|$l-k8s-view-token|api-server,token|sa|$letter:view"
        echo "導出|DH|$AGENT_NS|$l-db-reader-token|token|sa|$letter:db"
        echo "導出|$letter|$CICD_NS|approval-flow-endpoint|token,url|approval|$letter"
    done
    echo "導出|DH|$CONSOLE_NS|datamesh-console-trino-auth|TRINO_CLIENT_SECRET|trino|-"
    echo "外部|DH|$AGENT_NS|coding-github-token|token|ext|coding-github-token:$AGENT_NS:token:CODING_GITHUB_TOKEN"
    echo "外部|DH|$AGENT_NS|coding-anthropic-key|key|ext|coding-anthropic-key:$AGENT_NS:key:CODING_ANTHROPIC_KEY"
}

run_handler() { # <handler> <arg>
    local h="$1" a="$2"
    case "$h" in
        sa)       make_sa_secret "${a%%:*}" "${a##*:}" "$CUR_NAME" ;;
        approval) make_approval_endpoint "$a" ;;
        trino)    make_trino_auth ;;
        ext)      IFS=: read -r n ns k v <<<"$a"; make_external "$n" "$ns" "$k" "$v" ;;
    esac
}

# ---------------------------------------------------------------- 本体
n_ok=0; n_made=0; n_missing=0; n_skip=0; n_fail=0; changed_agent=0; changed_console=0
say "Secret の ${MODE}$( [ "$DRY_RUN" = 1 ] && echo ' (dry-run)') — 値は表示しません"
while IFS='|' read -r kind site ns name keys handler arg; do
    [ -n "$OPT_SITES" ] && ! in_list "$site" "$OPT_SITES" && continue
    [ -n "$OPT_ONLY" ] && ! in_list "$name" "$OPT_ONLY" && continue
    label="[$site] $ns/$name"
    if ! reachable "$site"; then printf '  ✗ %-62s 到達できません (kubeconfig/ログインを確認)\n' "$label"; n_fail=$((n_fail+1)); continue; fi
    have="$(secret_keys "$site" "$ns" "$name")"; exists=$?
    rotate=0; in_list "$name" "$OPT_ROTATE" && rotate=1
    complete=0
    if [ "$exists" = 0 ]; then
        complete=1; for k in $(echo "$keys" | tr ',' ' '); do in_list "$k" "$(echo "$have" | tr ',' ' ')" || complete=0; done
    fi
    if [ "$complete" = 1 ] && [ "$rotate" = 0 ]; then
        printf '  ✓ %-62s [%s] あり (キー: %s)\n' "$label" "$kind" "$have"; n_ok=$((n_ok+1)); continue
    fi
    state="なし"; [ "$exists" = 0 ] && state="キー不足 (あるキー: ${have:-なし} / 必要: $keys)"; [ "$rotate" = 1 ] && state="作り直し指定"
    if [ "$MODE" = check ]; then
        if [ "$kind" = 外部 ]; then
            v="${arg##*:}"; hint="未設定"; [ -n "${!v:-}" ] && hint="設定済み → apply で作成"
            printf '  ! %-62s [%s] %s (secrets.env の %s: %s)\n' "$label" "$kind" "$state" "$v" "$hint"; n_skip=$((n_skip+1))
        else
            printf '  ✗ %-62s [%s] %s\n' "$label" "$kind" "$state"; n_missing=$((n_missing+1))
        fi
        continue
    fi
    printf '  → %-62s [%s] %s: 作成します\n' "$label" "$kind" "$state"
    CUR_NAME="$name"; run_handler "$handler" "$arg"; rc=$?
    case "$rc" in
        0) n_made=$((n_made+1)); [ "$ns" = "$AGENT_NS" ] && changed_agent=1; [ "$ns" = "$CONSOLE_NS" ] && changed_console=1; [ "$DRY_RUN" = 1 ] || printf '    作成しました\n' ;;
        3) n_skip=$((n_skip+1)) ;;
        *) n_fail=$((n_fail+1)); warn "    失敗: $label (rc=$rc)" ;;
    esac
done < <(catalog)

echo
say "結果: あり=$n_ok / 作成=$n_made / 不足=$n_missing / 飛ばした=$n_skip / 失敗=$n_fail"
if [ "$MODE" = apply ] && [ "$DRY_RUN" = 0 ] && [ "$changed_agent" = 1 ] && [ "${NO_RESTART:-0}" != 1 ]; then
    if O DH get deploy ai-agent-orchestrator -n "$AGENT_NS" >/dev/null 2>&1; then
        say "ai-agent-platform の Secret を作ったので、orchestrator を再起動します (環境変数は、起動時に読まれるため)"
        O DH rollout restart deploy/ai-agent-orchestrator -n "$AGENT_NS" >/dev/null && ok "  再起動を指示しました"
    fi
fi
if [ "$MODE" = apply ] && [ "$DRY_RUN" = 0 ] && [ "$changed_console" = 1 ] && [ "${NO_RESTART:-0}" != 1 ]; then
    if O DH get deploy datamesh-console -n "$CONSOLE_NS" >/dev/null 2>&1; then
        say "datamesh-console の Secret を作ったので、Console を再起動します (環境変数は、起動時に読まれるため)"
        O DH rollout restart deploy/datamesh-console -n "$CONSOLE_NS" >/dev/null && ok "  再起動を指示しました"
    fi
fi
[ "$n_fail" = 0 ] && [ "$n_missing" = 0 ]
