#!/usr/bin/env bash
# =============================================================================
# droneshop.sh — quarkusdroneshop 4 クラスタ (A / B / C / DH) + 工場 (F) 一括運用ラッパー
#
#   ./droneshop.sh init                   対話で4クラスタを登録し clusters.env を作成 (パスワードは保存しない)
#   ./droneshop.sh repos      [-y] [-n]  デプロイで使う別リポジトリを隣に clone (無いものだけ。init の最後にも実行)
#   ./droneshop.sh up         [opts]      構築 (ミドルウェア → Skupper → CI/CD → データプロダクト → RHDH …)
#   ./droneshop.sh down       [opts]      撤去 (up の逆順。破壊的: --yes か確認入力が必要)
#   ./droneshop.sh redeploy   [target]    再デプロイ (apps | dataproducts | skupper | rhdh | all)
#   ./droneshop.sh publish-apps [opts]    Console・Gangi・Yata のイメージをビルドして quay.io にアップロード (クラスタは使わない)
#   ./droneshop.sh update-apps [opts]     Console・Gangi・Yata を quay.io のイメージで更新する (--only console,yata で一部だけ)
#   ./droneshop.sh stop       [opts]      アプリを replicas=0 に (クラスタ/オペレーターは残す)
#   ./droneshop.sh start      [opts]      stop したアプリを元の replicas に戻す
#   ./droneshop.sh status     [opts]      各クラスタの状態確認
#   ./droneshop.sh verify     [opts]      起動確認 (Deployment が揃っているか、Route が応答するか。読み取りだけ。NG があれば終了コード 1)
#   ./droneshop.sh secrets    check|apply  必要な Secret の確認 (check) / 足りないものだけ作成 (apply)。--rotate NAME で作り直し
#   ./droneshop.sh login      [opts]      各クラスタへ oc login (サイト別 kubeconfig に保存)
#   ./droneshop.sh overview               4 サイトの一覧 (接続・OpenShift の版・アプリ数・最後の実行・verify)
#   ./droneshop.sh preflight              実行前の確認 (API・ログイン・権限・StorageClass・Operator・ノード。読み取りだけ)
#   ./droneshop.sh history    [list [N]|show <id>|compare [<id> <id>]|delete <id>...|prune <N>|clear]   実行の記録 (Git の版・結果・時間)。前回との比較・削除
#   ./droneshop.sh keychain   set|check|delete <名前> / list   認証情報をキーチェーンに入れる。clusters.env には SITE_A_TOKEN=keychain:<名前> と書く
#   ./droneshop.sh doctor                 前提ツール・設定・ログイン状態の点検
#   ./droneshop.sh stages                 ステージ一覧
#
# 共通オプション:
#   --site A,B,C,DH,F   対象サイトを絞る           (既定: clusters.env の SITES。F は SITE_F_API があれば加わる)
#   --only s1,s2        指定ステージだけ実行
#   --skip s1,s2        指定ステージを飛ばす
#   --from stage        指定ステージから再開 (失敗後の再実行用)
#   --apps web,counter  redeploy apps の対象アプリを絞る
#   --user NAME         init/login のユーザー名 (既定: admin)
#   --web               login: ブラウザでログインする (oc login --web)。既定は、トークンもユーザー/パスワードも未設定のときだけ (LOGIN_WEB=0 で無効)。init の認証方法は、1 が、これ
#   -n, --dry-run       実行せず、何をどのクラスタで実行するかだけ表示
#   -y, --yes           down の確認を省略
#   --config FILE       設定ファイル (既定: ./clusters.env)
#
# 仕組み:
#   - サイトごとに別 kubeconfig (.droneshop/kubeconfig-<SITE>) を使うので、
#     `oc login` で他クラスタのログインを上書きしない。
#   - 実処理は既存の script/*.sh。確認プロンプトは ASSUME_YES=1 等の環境変数で
#     スキップする (script/lib/noninteractive.sh)。スクリプト単体実行は従来どおり対話式。
#   - 各ステージのログは .droneshop/logs/ に保存。
# =============================================================================
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$ROOT_DIR/script"
# shellcheck source=script/lib/cluster-guard.sh
source "$SCRIPTS/lib/cluster-guard.sh"   # 関数の定義だけ (init が、接続先の記録を読み書きする)
source "$SCRIPTS/lib/repos.sh"           # デプロイで使う別リポジトリの clone (init / repos)
source "$SCRIPTS/lib/keychain.sh"        # 認証情報の分離 (キーチェーン)・ログの伏せ字
source "$SCRIPTS/lib/demo-ns.sh"         # アプリの Namespace (ns_file)
STATE_DIR="${DRONESHOP_STATE_DIR:-$ROOT_DIR/.droneshop}"
LOG_DIR="$STATE_DIR/logs"
CONFIG_FILE="${DRONESHOP_CONFIG:-$ROOT_DIR/clusters.env}"

CICD_NS="quarkusdroneshop-cicd"
RHDH_NS="quarkusdroneshop-rhdh"
ALL_SITES="A B C DH F"

# 色: 実行コマンド=緑 / コメント・見出し=青 / エラー=赤 / 警告と結果=オレンジ
# 端末に出すときだけ色を付ける (ログファイルやパイプには、制御文字を入れない)。NO_COLOR=1 で無効、FORCE_COLOR=1 で強制
if { [ -t 1 ] || [ -t 2 ] || [ -n "${FORCE_COLOR:-}" ]; } && [ -z "${NO_COLOR:-}" ]; then
    RED=$'\033[31m'; GREEN=$'\033[32m'; BLUE=$'\033[34m'; ORANGE=$'\033[38;5;208m'; YELLOW="$ORANGE"; RESET=$'\033[0m'
else
    RED=''; GREEN=''; BLUE=''; ORANGE=''; YELLOW=''; RESET=''
fi

say()  { printf '%s\n' "${BLUE}$*${RESET}"; }                  # 見出し・説明 (青)
cmd()  { printf '%s\n' "${GREEN}$*${RESET}"; }                 # 実行するコマンド (緑)
ok()   { printf '%s\n' "${ORANGE}$*${RESET}"; }                # 結果 (オレンジ)
warn() { printf '%s\n' "${ORANGE}$*${RESET}" >&2; }            # 警告 (オレンジ)
err()  { printf '%s\n' "${RED}$*${RESET}" >&2; }                # エラー表示 (赤。終了しない)
die()  { printf '%s\n' "${RED}ERROR: $*${RESET}" >&2; exit 1; } # エラー (赤)

# ----------------------------------------------------------------------------
# 引数
# ----------------------------------------------------------------------------
DRY_RUN=0; YES=0
OPT_WEB="${LOGIN_WEB:-auto}"; OPT_USER="admin"; OPT_SITES=""; OPT_ONLY=""; OPT_SKIP=""; OPT_FROM=""; OPT_APPS=""; OPT_ROTATE=""
POSITIONAL=""

usage() { sed -n '2,39p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

CMD="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --site)    OPT_SITES="$(echo "${2:-}" | tr ',' ' ' | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
        --only)    OPT_ONLY="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --skip)    OPT_SKIP="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --from)    OPT_FROM="${2:-}"; shift 2 ;;
        --user)    OPT_USER="${2:-admin}"; shift 2 ;;
        --web)     OPT_WEB=1; shift ;;
        --rotate)  OPT_ROTATE="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --apps)    OPT_APPS="$(echo "${2:-}" | tr ',' ' ')"; shift 2 ;;
        --config)  CONFIG_FILE="${2:-}"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -y|--yes)  YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*)        die "不明なオプション: $1 (--help 参照)" ;;
        *)         POSITIONAL="$POSITIONAL $1"; shift ;;
    esac
done
POSITIONAL="${POSITIONAL# }"

# ----------------------------------------------------------------------------
# 設定読み込み (clusters.env)
# ----------------------------------------------------------------------------
if [ -f "$CONFIG_FILE" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
    set +a
fi
# playbooks/update-apps.yml で指定したタグは、clusters.env より優先する
for _a in CONSOLE:DATAMESH_CONSOLE_VERSION GANGI:GANGI_VERSION YATA:YATA_VERSION; do
    _v="UPDATE_${_a%%:*}_VERSION"
    if [ -n "${!_v:-}" ]; then export "${_a#*:}=${!_v}"; fi
done
# 値が keychain:<名前> の変数は、キーチェーンから取り出す (keychain コマンド自体と、--help は、解決しない)
trap 'cleanup_keychain' EXIT
case "$CMD" in keychain|-h|--help|help|"") ;; *) resolve_keychain_vars || exit 1 ;; esac
: "${SITES:=A B C DH}"
: "${APPS_A:=web counter}"
: "${APPS_B:=qdca10 qdca10pro inventory}"
: "${APPS_C:=homeofficebackend homeoffice-ui homecustomer-ui}"
: "${APPS_DH:=}"
: "${APPS_F:=factory}"
: "${FACTORY_DEMO:=1}"   # 工場デモ (A の production-control、工場の factory、サイト間の複製)。0 で無効
# 工場クラスタ (F) は、SITE_F_API を設定すると対象に加わる。無い間は、factory (模擬工場) を B で動かし、そのデータを工場のデータとする
if [ -n "${SITE_F_API:-}" ]; then
    case " $SITES " in *" F "*) ;; *) SITES="$SITES F" ;; esac
    FACTORY_SITE=F
else
    FACTORY_SITE=B
fi
: "${KEYCLOAK_SITES:=A B C DH}"
# TOPOLOGY=single は、A・B・C を 1 つのクラスタに集約する構成 (準備中)。指定なし (multi) は、サイトごとに別のクラスタ
: "${TOPOLOGY:=multi}"
case "$TOPOLOGY" in multi|single) ;; *) die "TOPOLOGY は multi か single です: $TOPOLOGY" ;; esac
# single では、ansible と子のスクリプトに、構成を渡す。AMQ Streams と Crunchy の Operator は、クラスタ全体に 1 組だけ入れる
if [ "$TOPOLOGY" = single ]; then
    export TOPOLOGY CLUSTER_WIDE_OPERATORS=true
    # 1 つのクラスタなので、B・C・DH は、A の接続先と AWS プロファイルを使う (clusters.env の値は変えない。multi に戻せば、元の値が使われる)
    for _s in B C DH; do
        _v="SITE_A_API"; [ -z "${!_v:-}" ] || printf -v "SITE_${_s}_API" '%s' "${!_v}"
        _v="SITE_A_AWS_PROFILE"; printf -v "SITE_${_s}_AWS_PROFILE" '%s' "${!_v:-}"
        unset "SITE_${_s}_KUBECONFIG"
    done
    unset _s _v
fi
# PARALLEL=1 で、PARALLEL_STAGES のステージは、サイトを並行して実行する (既定は、順番)。サイトどうしが独立したステージだけを入れる
: "${PARALLEL:=0}"
: "${PARALLEL_STAGES:=monitoring operators disk platform skupper-issue cicd factory-prepare}"
# 並行するステージのうち、最初のサイトを先に済ませるもの (platform は、B と C が、A の作る仮名化の鍵を読む)
: "${PARALLEL_FIRST_STAGES:=platform}"
# single は、サイトが同じクラスタを使うので、並行するステージを絞り、共有するもの (CICD の Namespace、Operator の設定) は
# 最初のサイト (A) が先に作る。効果が無い、または確かめていないステージは、順番のまま
if [ "${TOPOLOGY:-multi}" = single ]; then
    PARALLEL_STAGES="${SINGLE_PARALLEL_STAGES-platform cicd}"
    PARALLEL_FIRST_STAGES="platform cicd"
fi
: "${ENABLE_AIAGENT:=1}"
: "${ENABLE_VLLM:=0}"   # 使うときだけ ENABLE_VLLM=1
: "${ENABLE_GPU:=0}"     # 1 で、up の gpu ステージが、Qwen4 の GPU を確保する (米国 → APAC。課金が始まる)
# Operator の切り替え (vars/operators.yml の switch)。0 は入れない (入っているものは消さない)。
# Serverless と ACM は、構築の中で使う処理が無いので、既定は入れない。ほかは、使う機能の設定に合わせる
: "${ENABLE_SERVERLESS:=0}"
: "${ENABLE_ACM:=0}"     # script/acmdeploy.sh を使うときだけ 1
if [ -z "${ENABLE_GPU_OPERATORS:-}" ]; then
    ENABLE_GPU_OPERATORS=0; { [ "$ENABLE_GPU" = 1 ] || [ "$ENABLE_VLLM" = 1 ]; } && ENABLE_GPU_OPERATORS=1
fi
: "${ENABLE_RHOAI:=$ENABLE_AIAGENT}"
: "${ENABLE_CONNECTIVITY_LINK:=${ENABLE_MCP_GATEWAY:-0}}"

# ----------------------------------------------------------------------------
# サイト関連ヘルパー
# ----------------------------------------------------------------------------
valid_site() { case "$1" in A|B|C|DH|F) return 0 ;; *) return 1 ;; esac; }
site_cfg()   { local v="SITE_${1}_${2}"; echo "${!v:-}"; }
# SITE_<X>_KUBECONFIG を指定すると、既存の kubeconfig (例: ~/.kube/config) をそのまま使う
# (パスワード/トークンを clusters.env に書かずに済む)。未指定なら .droneshop/ 配下に専用ファイルを作る
# status 用: skupper CLI が無い環境 (コンテナなど) では、飛ばす (status 全体を失敗させない)
skupper_status() { # site ns
    if ! command -v skupper >/dev/null 2>&1; then echo "  (skupper CLI が無いため、飛ばします)"; return 0; fi
    KUBECONFIG="$(site_kc "$1")" skupper link status -n "$2" 2>&1 | sed 's/^/  /' || true
}
# homeoffice のシステム画面が A・B・C の Pod の状態を読むための権限と Secret を作る。3 サイトに届かないときは、警告だけ
setup_pod_monitor() {
    SITE_KUBECONFIG_A="$(site_kc A)" SITE_KUBECONFIG_B="$(site_kc B)" SITE_KUBECONFIG_C="$(site_kc C)" \
        "$SCRIPTS/pod-monitor-setup.sh" --apply || warn "  Pod の状態を読む設定を作れませんでした (A・B・C へのログインを確認してください)"
}
# init が clusters.env に書く既定のパス (…/.droneshop/kubeconfig-X) は、ホストの絶対パス。コンテナの中では、そのパスが無い。
# そのときだけ、この実行の STATE_DIR にある同名のファイルを使う (ホストでは、パスがあるので、何も変わらない。~/.kube/config など別名の指定も、変えない)
site_kc()    {
    local v="SITE_${1}_KUBECONFIG" p
    p="${!v:-$STATE_DIR/kubeconfig-$1}"
    if [ ! -e "$p" ] && [ "${p##*/}" = "kubeconfig-$1" ] && [ -f "$STATE_DIR/kubeconfig-$1" ]; then p="$STATE_DIR/kubeconfig-$1"; fi
    echo "$p"
}
site_ns() { demo_ns_of "$1"; }   # サイトのアプリの Namespace (script/lib/demo-ns.sh)
# single でまだ対応していないステージ。アプリとデータプロダクトのリポジトリが Namespace を固定しているもの、DH の機能でサイトに接続するもの
SINGLE_SKIP_STAGES="skupper-issue skupper-dh skupper-down automation"
# single の構築と撤去の前提: A・B・C が同じクラスタを指し、工場クラスタ F を使わない
check_single_config() {
    [ -n "$(site_cfg A API)" ] || die "TOPOLOGY=single では SITE_A_API が必要です (B・C・DH も、この接続先を使います)"
    [ -z "${SITE_F_API:-}" ] || die "TOPOLOGY=single は工場クラスタ F に対応していません (SITE_F_API を空にしてください)"
}
# single: A の接続情報を、B・C・DH の kubeconfig に写す。A が、いまの SITE_A_API にログインしているときだけ。
# 前のクラスタの接続情報が残っていると、そちらに命令を送るため、毎回、上書きする
# kubeconfig の接続先と認証 (比較にだけ使う。表示しない)
kc_identity() { KUBECONFIG="$1" oc config view --raw --minify -o 'jsonpath={.clusters[0].cluster.server} {.users[0].user}' 2>/dev/null; }
kc_server() { KUBECONFIG="$1" oc config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null; }
share_single_login() {
    local src server api s dst ns
    [ "$TOPOLOGY" = single ] && [ "$DRY_RUN" != 1 ] || return 0
    src="$(site_kc A)"; [ -s "$src" ] || return 0
    api="$(site_cfg A API)"
    server="$(KUBECONFIG="$src" oc whoami --show-server 2>/dev/null)" || return 0
    [ -n "$api" ] && [ "${server%/}" = "${api%/}" ] || return 0
    # 設定した接続先にログインしているので、A の記録も合わせる (合わせないと、クラスタを作り直すたびに A だけ止まる)
    cluster_guard_set "$src" "$server"
    for s in B C DH; do
        dst="$(site_kc "$s")"
        # 接続先と認証が同じなら、上書きしない。構築中に status などを実行しても、そのサイトの現在の Namespace が変わらないように
        ns=""
        if [ -s "$dst" ]; then
            [ "$(kc_identity "$dst")" != "$(kc_identity "$src")" ] || continue
            # 引き継ぐのは、同じクラスタのときだけ。作り直す前の Namespace は、新しいクラスタに無く、oc status が失敗する
            [ "$(kc_server "$dst")" != "$(kc_server "$src")" ] \
                || ns="$(KUBECONFIG="$dst" oc config view --minify -o 'jsonpath={..namespace}' 2>/dev/null)"
        fi
        ( umask 077; mkdir -p "$(dirname "$dst")" && command cp -f "$src" "$dst" ) || return 1
        [ -z "$ns" ] || KUBECONFIG="$dst" oc config set-context --current --namespace="$ns" >/dev/null 2>&1 || true
        chmod 600 "$dst"; cluster_guard_set "$dst" "$server"
    done
}
site_lower() { case "$1" in A) echo asite ;; B) echo bsite ;; C) echo csite ;; DH) echo dhsite ;; F) echo fsite ;; esac; }
site_apps()  {
    local v="APPS_$1" base a out=""
    base="${!v:-}"
    if [ "$FACTORY_DEMO" = 1 ]; then
        case "$1" in
            B) in_list production-control "$base" || base="$base production-control"
               [ "$FACTORY_SITE" = B ] && ! in_list factory "$base" && base="$base factory" ;;
        esac
    fi
    if [ -n "$OPT_APPS" ]; then
        for a in $OPT_APPS; do
            case " $base " in *" $a "*) out="$out $a" ;; esac
        done
        echo "${out# }"
    else
        echo "$base"
    fi
}
site_domain() { # https://api.<domain>:6443 -> <domain>
    local api; api="$(site_cfg "$1" API)"
    api="${api#https://api.}"; api="${api%%:*}"; api="${api%/}"
    echo "$api"
}
in_list() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# どれか 1 つでも SITE_<X>_API があれば、API が空のサイトは、対象にしない (全サイトの入力は、求めない)。--site で名指ししたときは、そのまま (未設定なら、エラーで知らせる)
any_site_api() { local s; for s in $ALL_SITES; do [ -n "$(site_cfg "$s" API)" ] && return 0; done; return 1; }
selected_sites() {
    local s out="" have_api=0
    any_site_api && have_api=1
    for s in $ALL_SITES; do
        in_list "$s" "$SITES" || continue
        if [ -z "$OPT_SITES" ] && [ "$have_api" = 1 ] && [ -z "$(site_cfg "$s" API)" ]; then continue; fi
        if [ -n "$OPT_SITES" ]; then in_list "$s" "$OPT_SITES" || continue; fi
        out="$out $s"
    done
    echo "${out# }"
}

# サイト指定を展開: ALL | KC | A,B,C 形式
expand_spec() {
    local spec="$1" sel s out=""
    sel="$(selected_sites)"
    case "$spec" in
        ALL) echo "$sel"; return ;;
        KC)  spec="$(echo "$KEYCLOAK_SITES" | tr ' ' ',')" ;;
    esac
    for s in $(echo "$spec" | tr ',' ' '); do
        in_list "$s" "$sel" && out="$out $s"
    done
    echo "${out# }"
}

# サイトのクラスタで任意コマンドを実行 (ASSUME_YES=1 で既存スクリプトの確認をスキップ)
in_site() {
    local site="$1"; shift
    if [ "$DRY_RUN" = 1 ]; then
        cmd "  [dry-run] ($site) $*"
        return 0
    fi
    env KUBECONFIG="$(site_kc "$site")" ASSUME_YES=1 DEMO_NS="$(site_ns "$site")" "$@"
}
# 読み取り専用の問い合わせ (dry-run でも実行する)
oc_site() { local site="$1"; shift; KUBECONFIG="$(site_kc "$site")" oc "$@"; }

# ----------------------------------------------------------------------------
# login
# ----------------------------------------------------------------------------
# ブラウザでログインする (oc login --web)。oc が、既定のブラウザを開き、ログインの結果を、手元のポートで受け取る。
# LOGIN_CALLBACK_PORT でポートを固定できる。ブラウザが開けない環境や、クラスターが非対応のときは、失敗で返る (呼び出し側が、他の方法に切り替える)
login_web() { # api kubeconfig
    local port=()
    [ -n "${LOGIN_CALLBACK_PORT:-}" ] && port=(--callback-port "$LOGIN_CALLBACK_PORT")
    echo "  ▶ ブラウザが開きます。ログイン画面でログインしてください (中断は Ctrl-C) — $1"
    KUBECONFIG="$2" oc login "$1" --web --insecure-skip-tls-verify=true ${port[@]+"${port[@]}"}
}

# single は、ログインするのは A だけ。B・C・DH は、A の接続情報を使う
site_login() {
    if [ "$TOPOLOGY" = single ]; then
        case "$1" in
            A) site_login_one A && share_single_login ;;
            B|C|DH)
                if [ "$DRY_RUN" = 1 ]; then cmd "  [dry-run] ($1) A の接続情報を使う"; return 0; fi
                site_login_one A && share_single_login ;;
            *) site_login_one "$1" ;;
        esac
    else site_login_one "$1"; fi
}
site_login_one() {
    local site="$1" api kc token user pass
    api="$(site_cfg "$site" API)"
    [ -n "$api" ] || { echo "SITE_${site}_API が未設定です (${CONFIG_FILE})" >&2; return 1; }
    kc="$(site_kc "$site")"

    if [ "$DRY_RUN" = 1 ]; then
        cmd "  [dry-run] ($site) oc login ${api} → ${kc}"
        return 0
    fi

    mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
    if KUBECONFIG="$kc" oc whoami &>/dev/null \
       && KUBECONFIG="$kc" oc whoami --show-server 2>/dev/null | grep -qF "${api%/}"; then
        ok "  $site: ログイン済み ($(KUBECONFIG="$kc" oc whoami)@${api})"
        return 0
    fi

    # API に届かないときは、ログインの問題ではない。いまの接続情報は消さずに、終わる
    if [ -s "$kc" ] && KUBECONFIG="$kc" oc whoami --request-timeout=10s 2>&1 | grep -qE 'no such host|connection refused|i/o timeout|no route to host|context deadline exceeded'; then
        echo "${site}: ${api} に接続できません。クラスタが停止しているか削除されています。クラスタを起動するか、SITE_${site}_API を今のクラスタに直してください" >&2
        return 1
    fi

    token="$(site_cfg "$site" TOKEN)"; user="$(site_cfg "$site" USER)"; pass="$(site_cfg "$site" PASSWORD)"
    ( umask 077; : > "$kc" )
    # ブラウザでログイン: --web (LOGIN_WEB=1) なら、常に。既定 (auto) は、トークンもユーザー/パスワードも未設定のとき。LOGIN_WEB=0 で使わない
    if [ -t 0 ] && { [ "$OPT_WEB" = 1 ] || { [ "$OPT_WEB" = auto ] && [ -z "$token" ] && [ -z "$user$pass" ]; }; }; then
        if login_web "$api" "$kc"; then ok "  $site: ログイン成功 ($(KUBECONFIG="$kc" oc whoami))"; return 0; fi
        warn "  $site: ブラウザでのログインに失敗しました。他の方法に切り替えます"; ( umask 077; : > "$kc" )
    fi
    if [ -n "$token" ]; then
        KUBECONFIG="$kc" oc login --server="$api" --token="$token" --insecure-skip-tls-verify=true >/dev/null
    elif [ -n "$user" ] && [ -n "$pass" ]; then
        KUBECONFIG="$kc" oc login "$api" -u "$user" -p "$pass" --insecure-skip-tls-verify=true >/dev/null
    elif [ -t 0 ]; then
        # 認証情報が未設定: oc 標準のプロンプトでパスワードを入力 (どこにも保存されない)
        echo "  ▶ $site: ${user:-$OPT_USER} のパスワードを入力してください (入力しても画面には表示されません) — ${api}"
        KUBECONFIG="$kc" oc login "$api" -u "${user:-$OPT_USER}" --insecure-skip-tls-verify=true </dev/tty
    else
        echo "画面の「⚙ 設定 → 接続先」で ${site} サイトのログイン情報を入力するか、SITE_${site}_TOKEN か SITE_${site}_USER/SITE_${site}_PASSWORD を設定するか、./droneshop.sh init を実行してください" >&2
        return 1
    fi || { echo "$site: oc login に失敗 (トークン期限切れの可能性)" >&2; return 1; }
    ok "  $site: ログイン成功 ($(KUBECONFIG="$kc" oc whoami))"
}

# ----------------------------------------------------------------------------
# クロスサイト値 (dataproducts sync-cross-site 用)
# ----------------------------------------------------------------------------
apicurio_url_of() {
    local site="$1" host
    host="$(oc_site "$site" get route -n "$(site_ns "$site")" -o json 2>/dev/null \
        | jq -r '[.items[] | select(.metadata.name | test("apicurio")) | .spec.host] | first // empty' 2>/dev/null)"
    [ -n "$host" ] && echo "http://$host"
}
kafka_external_of() {
    if [ "$TOPOLOGY" = single ]; then echo "shop-cluster-kafka-bootstrap.$(site_ns "$1").svc:9092"; return 0; fi
    oc_site "$1" get kafka shop-cluster -n "$(site_ns "$1")" -o json 2>/dev/null \
        | jq -r '[.status.listeners[]? | select(.name=="external") | .bootstrapServers] | first // empty' 2>/dev/null
}
export_cross_site_env() {
    [ "$DRY_RUN" = 1 ] && return 0
    if [ -z "${ASITE_APICURIO_REGISTRY_URL:-}" ] && [ -f "$(site_kc A)" ]; then
        ASITE_APICURIO_REGISTRY_URL="$(apicurio_url_of A || true)"
    fi
    if [ -z "${ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS:-}" ] && [ -f "$(site_kc A)" ]; then
        ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS="$(kafka_external_of A || true)"
    fi
    if [ -z "${BSITE_APICURIO_REGISTRY_URL:-}" ] && [ -f "$(site_kc B)" ]; then
        BSITE_APICURIO_REGISTRY_URL="$(apicurio_url_of B || true)"
    fi
    export ASITE_APICURIO_REGISTRY_URL="${ASITE_APICURIO_REGISTRY_URL:-}" \
           ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS="${ASITE_KAFKA_EXTERNAL_BOOTSTRAP_URLS:-}" \
           BSITE_APICURIO_REGISTRY_URL="${BSITE_APICURIO_REGISTRY_URL:-}"
    [ -n "$ASITE_APICURIO_REGISTRY_URL" ] || warn "  ASITE_APICURIO_REGISTRY_URL を自動取得できませんでした (clusters.env で指定可)"
}

# ----------------------------------------------------------------------------
# 各サイトの droneshop-config に「他サイトを指す値」を事前設定する。
# Tekton の push-oc-apps は ConfigMap から値を読んで Deployment env に焼き込むため、
# アプリのデプロイ (cicd) より前に入れておかないと空値で起動に失敗する
# (例: Registry API URL 'http:///apis/registry/v2' is not well-formed)。
# ----------------------------------------------------------------------------
ingress_domain_of() {
    oc_site "$1" get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null
}
# clusters.env の SITE_x_API (https://api.ocp.<id>.<sandbox>.opentlc.com:6443) から
# アプリのドメイン (apps.ocp.<id>.<sandbox>.opentlc.com) を導出する
apps_domain_from_api() {
    local api host
    api="$(site_cfg "$1" API)"
    host="${api#*://}"; host="${host%%[:/]*}"
    case "$host" in api.*) echo "apps.${host#api.}" ;; esac
}
# 実クラスタの Ingress ドメインを優先し、取れなければ clusters.env から導出する
site_apps_domain() {
    local d
    d="$(ingress_domain_of "$1")"
    [ -n "$d" ] || d="$(apps_domain_from_api "$1")"
    echo "$d"
}
sync_site_config() {
    local site="$1" local_reg a_reg dom_a dom_b dom_c patch ns
    ns="$(site_ns "$site")"
    [ "$DRY_RUN" = 1 ] && { cmd "  [dry-run] $site: droneshop-config を同期"; return 0; }
    local_reg="http://droneshop-apicurioregistry-kafkasql-service:8080"
    a_reg="$(apicurio_url_of A || true)"
    dom_a="$(site_apps_domain A)"; dom_b="$(site_apps_domain B)"; dom_c="$(site_apps_domain C)"
    patch="\"APICURIO_REGISTRY_URL\":\"$local_reg\""
    case "$site" in
        A)
            # web が customer-360 (B 産) のデシリアライズに使う B の Registry URL
            local b_reg; b_reg="$(apicurio_url_of B || true)"
            [ -n "$b_reg" ] || { warn "  A: B サイトの Registry URL を取得できません (platform 済みか確認)"; return 1; }
            patch="$patch,\"BSITE_APICURIO_REGISTRY_URL\":\"$b_reg\"" ;;
        B)
            [ -n "$a_reg" ] || { warn "  B: A サイトの Registry URL を取得できません (platform 済みか確認)"; return 1; }
            patch="$patch,\"ORDER_EVENTS_REGISTRY_URL\":\"$a_reg\",\"ASITE_APICURIO_REGISTRY_URL\":\"$a_reg\""
            # QDCA は Assembly Order Work (B で稼働) の出力 dispatch を購読する。
            # dispatch は B のローカル Registry でシリアライズされる。
            patch="$patch,\"ORDERS_IN_TOPIC\":\"dataproduct-assembly-dispatch\",\"ORDERS_IN_REGISTRY_URL\":\"$local_reg\"" ;;
        C)
            [ -n "$a_reg" ] || { warn "  C: A サイトの Registry URL を取得できません (platform 済みか確認)"; return 1; }
            # ドメインが空だと 'https://inventory-<ns>.' のような壊れた URL が書き込まれ、
            # 在庫ページ等が空になる。A/B にログインできていない場合は書き込まずに失敗させる。
            [ -n "$dom_a" ] && [ -n "$dom_b" ] || { warn "  C: A/B の Ingress ドメインを取得できません (A/B に login 済みか確認)"; return 1; }
            patch="$patch,\"ASITE_APICURIO_REGISTRY_URL\":\"$a_reg\""
            # Cluster Settings の既定ドメイン (homeoffice-backend が起動時に DB へ反映)。
            # クラスタは新規ビルドのたびに変わるため clusters.env / 実 Ingress から毎回決める。
            patch="$patch,\"CLUSTER_DOMAIN_A\":\"$dom_a\",\"CLUSTER_DOMAIN_B\":\"$dom_b\",\"CLUSTER_DOMAIN_C\":\"$dom_c\""
            patch="$patch,\"INVENTORY_API_URL\":\"https://inventory-$(site_ns B).$dom_b\""
            patch="$patch,\"HEALTH_URL_WEB\":\"https://web-$(site_ns A).$dom_a/q/health\""
            patch="$patch,\"HEALTH_URL_COUNTER\":\"https://counter-$(site_ns A).$dom_a/q/health\""
            patch="$patch,\"HEALTH_URL_INVENTORY\":\"https://inventory-$(site_ns B).$dom_b/q/health\""
            patch="$patch,\"HEALTH_URL_QDCA10\":\"https://qdca10-$(site_ns B).$dom_b/q/health\""
            patch="$patch,\"HEALTH_URL_QDCA10PRO\":\"https://qdca10pro-$(site_ns B).$dom_b/q/health\"" ;;
    esac
    # 新しいクラスターでは、droneshop-config は、まだ無い (cicd の pipeline config が作るが、config ステージは、その前)。
    # 無ければ、同じひな形 (openshift/droneshop-configmap.yaml) だけを適用する。cicd が、あとで、同じものを、適用し直しても、変わらない
    if ! oc_site "$site" get cm droneshop-config -n "$ns" >/dev/null 2>&1; then
        if ! oc_site "$site" get ns "$ns" >/dev/null 2>&1; then
            # ログインが切れていても、get は失敗する。先に、それを見分ける (「namespace が無い」と、取り違えない)
            oc_site "$site" whoami >/dev/null 2>&1 \
                || { warn "  $site: OpenShift にログインできていません (トークンの期限切れなど)。ログインし直してください: ./runner.sh login $site (または ./droneshop.sh login --site $site)"; return 1; }
            warn "  $site: namespace $ns がありません (platform 済みか確認)"; return 1
        fi
        say "  $site: droneshop-config が無いので、ひな形から作ります"
        oc_site "$site" apply -f "$(DEMO_NS="$ns" ns_file "$ROOT_DIR/openshift/droneshop-configmap.yaml")" -n "$ns" >/dev/null \
            || { warn "  $site: droneshop-config を作れませんでした"; return 1; }
    fi
    oc_site "$site" patch cm droneshop-config -n "$ns" --type=merge -p "{\"data\":{$patch}}" >/dev/null \
        && ok "  $site: droneshop-config を同期"
}

# homeoffice-backend の Deployment env が空/古い場合に droneshop-config の値で補正する。
# パイプラインは実行時点の ConfigMap 値を Deployment に焼き込むため、config より前に
# cicd が走った場合などに INVENTORY_API_URL / HEALTH_URL_* が空のまま残ることがある。
heal_homeoffice_env() {
    local site="$1" key cur want args=() ns
    ns="$(site_ns "$1")"
    [ "$DRY_RUN" = 1 ] && return 0
    oc_site "$site" get deployment homeoffice-backend -n "$ns" >/dev/null 2>&1 || return 0
    for key in CLUSTER_DOMAIN_A CLUSTER_DOMAIN_B CLUSTER_DOMAIN_C INVENTORY_API_URL ASITE_APICURIO_REGISTRY_URL HEALTH_URL_WEB HEALTH_URL_COUNTER \
               HEALTH_URL_QDCA10 HEALTH_URL_QDCA10PRO HEALTH_URL_INVENTORY; do
        want="$(oc_site "$site" get cm droneshop-config -n "$ns" -o jsonpath="{.data.${key}}" 2>/dev/null)"
        cur="$(oc_site "$site" get deployment homeoffice-backend -n "$ns" \
               -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name=='${key}')].value}" 2>/dev/null)"
        [ -n "$want" ] && [ "$want" != "$cur" ] && args+=("${key}=${want}")
    done
    if [ ${#args[@]} -gt 0 ]; then
        say "  $site: homeoffice-backend の env を droneshop-config に合わせて補正 (${#args[@]} 件)"
        oc_site "$site" set env deployment/homeoffice-backend -n "$ns" "${args[@]}" >/dev/null
    fi
}

# ----------------------------------------------------------------------------
# ステージ実装: do_stage <stage> <site>
# ----------------------------------------------------------------------------
# 仮名化の秘密の値は全サイトで同じ。B・C は A の値を使う (無いと、投入ジョブが起動できず Sync が待ち続ける)。
# 値は画面・ログ・コマンドの引数に出さず、環境変数で渡す
load_pseudonym_secret() { # site
    case "$1" in B|C) ;; *) return 0 ;; esac
    [ "$DRY_RUN" = 1 ] && return 0
    [ -z "${PSEUDONYM_SECRET:-}" ] || return 0
    local v
    v="$(oc_site A get secret dataproducts-pseudonym -n "$(site_ns A)" -o 'jsonpath={.data.secret}' 2>/dev/null | base64 -d)" || v=""
    if [ -z "$v" ]; then warn "  $1: A の Secret dataproducts-pseudonym を読めません (A の platform が済んでいて、ログインしているか確認してください)"; return 0; fi
    export PSEUDONYM_SECRET="$v"
}

# データプロダクトのジョブの確認 (10 分) は、サイトごとに待たず、最後のサイトの後に 1 回だけ行う
automation_site() { # A|B|C
    local record="$STATE_DIR/dataproducts-recheck" s first="" last=""
    for s in $(selected_sites); do
        case "$s" in A|B|C) first="${first:-$s}"; last="$s" ;; esac
    done
    [ "$DRY_RUN" = 1 ] || [ "$1" != "$first" ] || command rm -f "$record"
    local rc=0
    in_site "$1" env SYNC_RECHECK_FILE="$record" "$SCRIPTS/automation.sh" site "$1" || rc=$?
    if [ "$1" = "$last" ]; then
        in_site "$1" "$SCRIPTS/dataproducts-sync.sh" recheck "$record" \
            || warn "  止まったデータプロダクトのジョブがあります。上の表示を確認してください"
    fi
    return "$rc"
}

# 工場連携の有効化 (B はファサード、A は見積もりと工場への依頼)。有効化済みなら何もしない (再起動を避ける)。
# 有効化は droneshop-config の値なので、アプリが未配備でも先に設定する (パイプラインと Sync が後から終わっても、有効な状態で起動する)。
# できないときは、警告して飛ばす (up は止めない)
factory_enable() { # B|A
    local site="$1" key kc data
    case "$site" in
        B) key=DRONESHOP_FACADE_ENABLED ;;
        A) key=DRONESHOP_CONFIGURATOR_ENABLED ;;
        *) return 0 ;;
    esac
    if [ "$DRY_RUN" != 1 ]; then
        kc="$(site_kc "$site")"
        data="$(KUBECONFIG="$kc" oc get configmap droneshop-config -n "$(site_ns "$site")" -o "jsonpath={.data.$key}" 2>/dev/null)"
        [ "$data" != true ] || { echo "  $site: 工場連携は有効です。変更しません"; return 0; }
        if [ "$site" = A ]; then
            data="$(KUBECONFIG="$(site_kc B)" oc get configmap droneshop-config -n "$(site_ns B)" -o 'jsonpath={.data.DRONESHOP_FACADE_ENABLED}' 2>/dev/null)"
            [ "$data" = true ] || { warn "  A: B の工場連携が有効でないため、飛ばします"; return 0; }
        fi
    fi
    in_site "$site" "$SCRIPTS/factory-demo.sh" enable --site "$site" --apply \
        || warn "  $site: 工場連携を有効にできませんでした。factory-demo.sh enable --site $site --apply を手で実行してください"
}

ensure_source_env() {
    [ -f "$ROOT_DIR/source.env" ] && return 0
    [ "$DRY_RUN" = 1 ] && return 0
    warn "  source.env が無いため既定値で作成します"
    cat > "$ROOT_DIR/source.env" <<'EOF'
AMQ_STREAMS=y
CONFIGURE_POSTGRES=y
DELETE_DEPLOYMENT=false
DEBUG=-v
EOF
}

# ---------------- GPU (Qwen4)。米国のクラスター → APAC の EC2 の順に確保する (script/gpu-acquire.sh) ----------------
gpu_state_env() { echo "$STATE_DIR/gpu-llm.env"; }
gpu_aws_profile() { local p; p="$(site_cfg DH AWS_PROFILE)"; echo "${p:-${AWS_PROFILE:-}}"; }

# APAC の EC2 の記録 (.droneshop/gpu-llm.env) があれば、LLM の接続先 (LLM_API_BASE_URL / LLM_MODEL / LLM_API_KEY) を、環境に設定する。
# キーは、画面にも引数にも出さない。接続先 (公開 IP) は、AWS に問い合わせる (script/gpu-ec2-vllm.sh url)。設定できたら 0
load_gpu_llm_env() {
    local f u k m prof; f="$(gpu_state_env)"
    [ -f "$f" ] || return 1
    prof="$(gpu_aws_profile)"
    u="$(env ${prof:+AWS_PROFILE="$prof"} STATE_DIR="$STATE_DIR" "$SCRIPTS/gpu-ec2-vllm.sh" url 2>/dev/null | grep -m1 '^https://')" || true
    [ -n "$u" ] || return 1
    k="$(sed -n 's/^LLM_API_KEY=//p' "$f")"; m="$(sed -n 's/^LLM_MODEL=//p' "$f")"
    [ -n "$k" ] || return 1
    export LLM_API_BASE_URL="$u" LLM_MODEL="${m:-qwen4-35b-a3b}" LLM_API_KEY="$k"
    return 0
}

# 接続先が応答するまで待つ (モデルのダウンロードと起動に、数十分かかる)。キーは、権限 0600 のヘッダーファイルで渡す (ps に出さない)
gpu_wait_ready() {
    local hf code end; hf="$(umask 077; mktemp)"
    printf 'Authorization: Bearer %s\n' "$LLM_API_KEY" > "$hf"
    end=$(( $(date +%s) + ${GPU_READY_TIMEOUT:-3600} ))
    while :; do
        code="$(curl -sk -m 10 -o /dev/null -w '%{http_code}' -H "@$hf" "${LLM_API_BASE_URL%/}/models" 2>/dev/null)"
        [ "$code" = 200 ] && { command rm -f "$hf"; return 0; }
        [ "$(date +%s)" -ge "$end" ] && { command rm -f "$hf"; return 1; }
        sleep "${GPU_READY_INTERVAL:-30}"
    done
}

do_stage() {
    local stage="$1" site="$2" apps lower
    lower="$(site_lower "$site")"
    if [ "$TOPOLOGY" = single ] && in_list "$stage" "$SINGLE_SKIP_STAGES"; then
        say "  TOPOLOGY=single のため、$stage は飛ばします"; return 0
    fi
    case "$stage" in
        # ---------------- テスト用 (DRONESHOP_TEST_PLAN で計画を差し替えたときだけ使う) ----------------
        test-ok)       echo "test-ok $site"; sleep "${TEST_SLEEP:-0}" ;;
        test-fail)     echo "line1"; echo "エラー: test-fail $site"; return 7 ;;
        test-leak)     echo "leak: ${SITE_A_TOKEN:-none}" ;;
        test-hang)     echo "test-hang $site"; sleep 60 ;;
        test-nap)      echo "test-nap $site"; sleep 3 ;;
        # ---------------- up ----------------
        login)         site_login "$site" ;;
        # ノードのルートディスク (AWS の EBS) を、DISK_SIZE_GB まで広げる。足りていれば何もしない。
        # 未設定、または、AWS の認証情報 (SITE_<X>_AWS_PROFILE か AWS_PROFILE / AWS_ACCESS_KEY_ID) が無いサイトは、飛ばして警告する。
        # ビルドや Operator で、他より先にディスクを使うため、monitoring や operators の前に置く
        disk)
            if [ -z "${DISK_SIZE_GB:-}" ]; then say "  DISK_SIZE_GB が未設定のため、ディスクの拡張は飛ばします"; return 0; fi
            # 1 クラスタ構成は、どのサイトも同じノードなので、最初のサイトで 1 回だけ行う
            if [ "$TOPOLOGY" = single ]; then
                local _first; _first="$(selected_sites)"
                if [ "$site" != "${_first%% *}" ]; then say "  TOPOLOGY=single: ディスクは site=${_first%% *} で確認するので、飛ばします"; return 0; fi
            fi
            local _prof; _prof="$(site_cfg "$site" AWS_PROFILE)"
            if [ -z "$_prof" ] && [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
                warn "  $site: AWS の認証情報 (SITE_${site}_AWS_PROFILE など) が無いため、ディスクの拡張は飛ばします"; return 0
            fi
            local _aws=(); [ -n "$_prof" ] && _aws=(AWS_PROFILE="$_prof")
            if [ "$DRY_RUN" = 1 ]; then
                in_site "$site" env ${_aws[@]+"${_aws[@]}"} SIZE="$DISK_SIZE_GB" APPLY=1 ONLY_GROW=1 "$SCRIPTS/node-disk-expand.sh"; return 0
            fi
            local _n
            for _n in $(oc_site "$site" get nodes -o name); do
                in_site "$site" env ${_aws[@]+"${_aws[@]}"} SIZE="$DISK_SIZE_GB" NODE="${_n#node/}" APPLY=1 ONLY_GROW=1 "$SCRIPTS/node-disk-expand.sh" || return 1
            done ;;
        # Prometheus の保持を絞る (既定 15 日・上限なしだと、単一ノードで DiskPressure になる)。他のステージより前に入れる
        monitoring)    in_site "$site" "$SCRIPTS/monitoring-retention.sh" ;;
        rhdh-setup)    in_site "$site" "$SCRIPTS/developer-hub.sh" setup ;;
        keycloak)
            # Keycloak 本体があっても rhdh レルム/クライアント/ユーザーが無いことがあるため、
            # スキップせず毎回実行する (developer-hub.sh keycloak は冪等)。
            in_site "$site" "$SCRIPTS/developer-hub.sh" keycloak ;;
        platform)
            ensure_source_env
            ( load_pseudonym_secret "$site"; in_site "$site" env PLATFORM_SITE="$site" "$SCRIPTS/ocpdeploy.sh" setup ) ;;
        # Operator の導入は、すべて Ansible (playbooks/operators.yml。一覧は vars/operators.yml)。シェルの各ステージは、入っているかを確かめるだけ
        operators)
            command -v ansible-playbook >/dev/null 2>&1 || die "ansible-playbook がありません。Ansible を入れてください (operators ステージは Ansible で Operator を入れます)"
            in_site "$site" env ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False \
                ENABLE_SERVERLESS="$ENABLE_SERVERLESS" ENABLE_ACM="$ENABLE_ACM" ENABLE_GPU_OPERATORS="$ENABLE_GPU_OPERATORS" \
                ENABLE_RHOAI="$ENABLE_RHOAI" ENABLE_CONNECTIVITY_LINK="$ENABLE_CONNECTIVITY_LINK" \
                ansible-playbook "$ROOT_DIR/playbooks/operators.yml" -e "site=$site" || return 1
            # Kafka Console の監視対象。1 クラスタ構成は、指定が無ければ 3 サイトの Namespace
            local watch="${CONSOLE_WATCH_NAMESPACES:-}"
            [ -n "$watch" ] || [ "${TOPOLOGY:-multi}" != single ] || watch="openshift-operators,$(site_ns A),$(site_ns B),$(site_ns C)"
            [ -z "$watch" ] || in_site "$site" "$SCRIPTS/console-watch-ns.sh" "$watch" ;;
        # Apicurio の全体の互換性ルール (BACKWARD)。ルールが無いと、古いデータを読めないスキーマが登録できてしまう。届かなければ警告だけ
        registry-rules) in_site "$site" "$SCRIPTS/apicurio-compat-rule.sh" ;;
        factory-platform) in_site "$site" env FACTORY_SITE="$FACTORY_SITE" ASSUME_YES=1 "$SCRIPTS/factory-demo.sh" platform --site F --apply ;;
        factory-link|factory-prepare)
            if [ "$FACTORY_DEMO" != 1 ]; then warn "  $site: FACTORY_DEMO=0 のため、飛ばします"; return 0; fi
            factory_stage "${stage#factory-}" "$site" ;;
        factory-enable)
            if [ "$FACTORY_DEMO" != 1 ]; then warn "  $site: FACTORY_DEMO=0 のため、飛ばします"; return 0; fi
            factory_enable "$site" ;;
        skupper-issue) in_site "$site" env SKUPPER_SITE="$site" SKUPPER_PHASE=issue "$SCRIPTS/ocpdeploy.sh" skupper deploy ;;
        skupper-link)
            # single は Skupper を使わない。MirrorMaker2 を、クラスタ内の Service につなぐだけ
            if [ "$TOPOLOGY" = single ]; then in_site "$site" env SKUPPER_SITE="$site" "$SCRIPTS/ocpdeploy.sh" site-link
            else in_site "$site" env SKUPPER_SITE="$site" SKUPPER_PHASE=link  "$SCRIPTS/ocpdeploy.sh" skupper deploy; fi ;;
        skupper-dh)    in_site "$site" env SKUPPER_SITE=DH SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper deploy ;;
        config) sync_site_config "$site" && { [ "$site" = C ] && { heal_homeoffice_env "$site"; setup_pod_monitor; }; true; } ;;
        gitops-setup)
            # A・B・C で、アプリを Argo CD で配備できる状態にする (Operator・ラベル・品質ゲートの RBAC)。
            # アプリの Application は、cicd ステージ (pipeline deploy) が、Pipeline の適用の前に作る。
            apps="$(site_apps "$site")"
            if [ -z "$apps" ]; then warn "  $site: 対象アプリなし。スキップ"; return 0; fi
            in_site "$site" "$SCRIPTS/gitops.sh" setup ;;
        cicd)
            apps="$(site_apps "$site")"
            if [ -z "$apps" ]; then warn "  $site: 対象アプリなし。スキップ"; return 0; fi
            in_site "$site" "$SCRIPTS/ocpdeploy.sh" pipeline config || return 1
            # production-control は Secret production-db が無いと起動できないので、配備の前に DB を用意する
            if [ "$FACTORY_DEMO" = 1 ] && [ "$site" = B ] && in_list production-control "$apps"; then
                in_site "$site" env ASSUME_YES=1 "$SCRIPTS/factory-demo.sh" db --site B --apply || return 1
            fi
            # web のテストは、他のサービスに注文を処理させる。この実行に cicd-web があれば、web は、そこで作る
            if [ "${DEFER_WEB:-0}" = 1 ] && in_list web "$apps"; then
                apps="$(printf '%s\n' $apps | grep -vx web | tr '\n' ' ')"; apps="${apps% }"
                say "  web は、他のアプリの配備を待ってから、cicd-web で作ります"
            fi
            # 空の PIPELINE_APPS は、対話の選択になるので、呼ばない
            if [ -n "$apps" ]; then in_site "$site" env PIPELINE_APPS="$apps" "$SCRIPTS/ocpdeploy.sh" pipeline deploy || return 1; fi
            # pipeline deploy は droneshop-config をテンプレートで適用し直し、config ステージが
            # 書いたキーを消す。push-oc-apps が ConfigMap を読むのはテスト完了後なので、
            # ここで書き直せば間に合う。
            sync_site_config "$site" || return 1
            # 生産管理の担当者画面 (/admin) のログインを用意する。失敗しても up は止めない
            if [ "$FACTORY_DEMO" = 1 ] && [ "$site" = B ] && in_list production-control "$apps"; then
                in_site "$site" "$SCRIPTS/production-oidc.sh" \
                    || warn "  生産管理のログインを設定できませんでした。production-oidc.sh を手で実行してください"
            fi
            [ "$site" = C ] && heal_homeoffice_env "$site"
            return 0 ;;
        cicd-web)
            in_list web "$(site_apps "$site")" || { say "  web は、site=$site の対象ではないので、飛ばします"; return 0; }
            wait_web_dependencies
            in_site "$site" env PIPELINE_APPS=web "$SCRIPTS/ocpdeploy.sh" pipeline deploy || return 1
            sync_site_config "$site" || return 1 ;;
        dataproducts)
            export_cross_site_env
            ( load_pseudonym_secret "$site"; in_site "$site" "$SCRIPTS/ocpdeploy.sh" dataproducts deploy --site "$lower" ) ;;
        rhdh-deploy)
            CLUSTER_DOMAIN_A="$(site_apps_domain A)"; CLUSTER_DOMAIN_B="$(site_apps_domain B)"; CLUSTER_DOMAIN_C="$(site_apps_domain C)"
            export CLUSTER_DOMAIN_A CLUSTER_DOMAIN_B CLUSTER_DOMAIN_C
            # clusters.env の A/B/C の API ドメインを渡し、secrets-rhdh.yaml の K8S_CLUSTER_URL_* を最新クラスタで上書きさせる
            for _s in A B C; do
                _d="$(site_domain "$_s")"
                [ -n "$_d" ] && export "SITE_DOMAIN_$_s=$_d"
            done
            if [ -z "${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
                GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"; export GITHUB_TOKEN
            fi
            [ -n "${GITHUB_TOKEN:-}" ] || warn "  GITHUB_TOKEN 未設定: deploy 中に入力を求められます"
            if [ "$DRY_RUN" = 1 ] || ! oc_site "$site" get istag rhdh-hub-custom:2.1 -n "$RHDH_NS" &>/dev/null; then
                say "  カスタム RHDH イメージが無いためビルドします (時間がかかります)"
                in_site "$site" "$SCRIPTS/developer-hub.sh" customimage-21 || return 1
            fi
            # 作りたてのときは、deploy が起動の前にトークンを設定するので、A/B/C の接続先も渡す
            # shellcheck disable=SC2046
            in_site "$site" env $(rhdh_site_env) "$SCRIPTS/developer-hub.sh" deploy || return 1
            rhdh_system_token "$site" ;;
        openmetadata)
            in_site "$site" "$SCRIPTS/openmetadata.sh" deploy ;;
        openmetadata-register)
            # DB を復元した後に、git のデータプロダクト、用語、契約を登録する (すでにあるものは上書きしない)。失敗しても構築は続ける
            in_site "$site" "$SCRIPTS/openmetadata-register-all.sh" --apply \
                || warn "  OpenMetadata の登録が一部できませんでした。./droneshop.sh の openmetadata-register で、やり直せます" ;;
        console)
            # A/B/C の Flink / Apicurio の Route から接続先を自動設定するため、各サイトの kubeconfig を渡す
            local _x="" _s
            for _s in A B C; do
                [ -n "$(site_cfg "$_s" API)" ] && _x="$_x SITE_KUBECONFIG_$_s=$(site_kc "$_s")"
            done
            # shellcheck disable=SC2086
            in_site "$site" env $_x "$SCRIPTS/datamesh-console.sh" deploy ;;
        # セキュリティ診断 (Yata Security Insight)。デモの本体ではないので、失敗しても構築は続ける。ENABLE_YATA=0 で飛ばす
        yata)
            if [ "${ENABLE_YATA:-1}" != 1 ]; then warn "  ENABLE_YATA!=1 のためスキップ"; return 0; fi
            if ! in_site "$site" "$SCRIPTS/yata.sh" deploy; then
                [ "${YATA_REQUIRED:-0}" != 1 ] || return 1
                warn "  Yata の配備ができませんでした。./droneshop.sh up --only yata で、やり直せます"
            fi ;;
        # 負荷テストツール (Gangi Performance Suite)。負荷をかける対象 (A/B/C) とは別の DH に置く。ENABLE_GANGI=0 で飛ばす
        gangi)
            if [ "${ENABLE_GANGI:-1}" != 1 ]; then warn "  ENABLE_GANGI!=1 のためスキップ"; return 0; fi
            local _g=""
            [ -n "$(site_cfg A API)" ] && _g="SITE_KUBECONFIG_A=$(site_kc A)"
            # shellcheck disable=SC2086
            in_site "$site" env $_g "$SCRIPTS/gangi.sh" deploy ;;
        secrets)       run_secrets apply ;;
        # Console の受け入れ検査・データプロダクトのリリース・watcher の定義を入れる (起動と Sync は人が行う)
        automation)
            if [ "$site" = DH ]; then in_site "$site" "$SCRIPTS/automation.sh" hub
            else automation_site "$site"; fi ;;
        gitops)        in_site "$site" "$SCRIPTS/gitops.sh" apply ;;
        # Qwen4 の GPU を確保する (任意。ENABLE_GPU=1 のときだけ)。米国のクラスターを試し、だめなら APAC の EC2 を順に試す。
        # APAC で確保したときは、接続先を LLM_API_BASE_URL などに設定して、次の aiagent ステージが使う。確保に時間がかかるので、aiagent の直前に置く
        gpu)
            if [ "$ENABLE_GPU" != 1 ]; then say "  ENABLE_GPU!=1 のため、GPU の確保は飛ばします"; return 0; fi
            if [ -n "${LLM_API_BASE_URL:-}" ]; then say "  LLM_API_BASE_URL があるため、GPU の確保は飛ばします"; return 0; fi
            say "  Qwen4 の GPU を確保します (米国のクラスター → APAC の EC2。課金が始まります。自動終了: ${ENSURE_HOURS:-4} 時間)"
            # 新しい環境で要る準備。米国側は GPU を認識させる CR、APAC 側は既定の VPC。
            # VPC は、米国で取れる場合も作る (後で AI Agent が APAC に切り替えるとき、AI Agent の IAM では作れない)
            in_site "$site" "${GPU_SETUP_CMD:-$SCRIPTS/gpu-setup.sh}" operators || return 1
            local gpu_prof; gpu_prof="$(gpu_aws_profile)"
            if [ -n "$gpu_prof" ] || [ -n "${AWS_ACCESS_KEY_ID:-}" ]; then
                in_site "$site" env APPLY=1 ${gpu_prof:+AWS_PROFILE="$gpu_prof"} ${GPU_TYPES:+GPU_TYPES="$GPU_TYPES"} "${GPU_EC2_CMD:-$SCRIPTS/gpu-ec2-vllm.sh}" prepare \
                    || warn "  APAC の既定の VPC を作れないリージョンがあります (そのリージョンは、確保で飛ばします)"
            else
                warn "  AWS の認証情報が無いため、APAC の既定の VPC は確認しません"
            fi
            in_site "$site" env APPLY=1 STATE_DIR="$STATE_DIR" ${ENSURE_HOURS:+ENSURE_HOURS="$ENSURE_HOURS"} ${GPU_TYPES:+GPU_TYPES="$GPU_TYPES"} \
                $( p="$(gpu_aws_profile)"; [ -n "$p" ] && echo "AWS_PROFILE=$p" ) "$SCRIPTS/gpu-acquire.sh" || return 1
            [ "$DRY_RUN" = 1 ] && return 0
            if [ -f "$(gpu_state_env)" ]; then
                load_gpu_llm_env || { warn "  APAC の EC2 の接続先を取得できません。aiagent は、LLM の接続先が無く、失敗することがあります"; return 0; }
                say "  APAC の EC2 の Qwen4 の応答を待ちます (数十分)"
                if gpu_wait_ready; then ok "  Qwen4 が応答しました: ${LLM_API_BASE_URL} (model: ${LLM_MODEL})"
                else warn "  ${GPU_READY_TIMEOUT:-3600} 秒待っても、応答しません。./script/gpu-ec2-vllm.sh status で確認してください (自動終了は、起動から ${ENSURE_HOURS:-4} 時間後)"; fi
            else
                warn "  米国のクラスターで確保しました。モデル (vllm-qwen4-35b-a3b) の起動は、AI Agent (チャットの gpu_up) か、手で行ってください。LLM の接続先は、別に LLM_API_BASE_URL で指定してください"
            fi ;;
        aiagent)
            if [ "$ENABLE_AIAGENT" != 1 ]; then warn "  ENABLE_AIAGENT!=1 のためスキップ"; return 0; fi
            # init で保存した LLM_API_KEY (.droneshop/secrets.env) を、環境に読む (source はしない)
            if [ -z "${LLM_API_KEY:-}" ] && [ -f "$STATE_DIR/secrets.env" ]; then
                LLM_API_KEY="$(sed -n 's/^LLM_API_KEY=//p' "$STATE_DIR/secrets.env" | tail -1)"; [ -n "$LLM_API_KEY" ] && export LLM_API_KEY
            fi
            # gpu ステージで APAC に確保した記録があれば、その接続先を使う (--only aiagent の再実行でも)
            if [ -z "${LLM_API_BASE_URL:-}" ] && [ "$DRY_RUN" != 1 ] && load_gpu_llm_env; then say "  APAC の EC2 の Qwen4 を、LLM の接続先に使います: ${LLM_API_BASE_URL}"; fi
            # init で保存した Keycloak のパスワード (nmushino / user1〜user3) を、環境に読む (source はしない。環境に既にあれば、それを使う)
            local _kv
            for _kv in KEYCLOAK_INITIAL_USER_PASSWORD KEYCLOAK_USER_PASSWORD; do
                if [ -z "${!_kv:-}" ] && [ -f "$STATE_DIR/secrets.env" ]; then
                    _v="$(sed -n "s/^${_kv}=//p" "$STATE_DIR/secrets.env" | tail -1)"; [ -n "$_v" ] && export "$_kv=$_v"
                fi
            done; unset _v _kv
            in_site "$site" "$SCRIPTS/aiagent.sh" setup || return 1
            # LLM: LLM_API_BASE_URL (+LLM_API_KEY/LLM_MODEL) があれば外部 API。
            # 既定では vLLM を起動しない (Qwen3 は廃止)。GPU ノード上の Qwen3-32B-FP8 を使うときだけ ENABLE_VLLM=1
            # 普段使いの LLM は Gemma 4 E2B (CPU、llama.cpp)。GPU も外部 API も無くても動く。常に配置する
            in_site "$site" "$SCRIPTS/aiagent.sh" gemma || return 1
            if [ -z "${LLM_API_BASE_URL:-}" ] && [ "${ENABLE_VLLM:-0}" != 1 ]; then
                export LLM_API_BASE_URL="http://llama-gemma4-e2b.ai-model-serving.svc.cluster.local:8080/v1" LLM_API_KEY="not-needed" LLM_MODEL="gemma4-e2b"
                say "  大型モデル (GPU / 外部 API) の指定がないため、接続先は Gemma 4 E2B にします"
            fi
            if [ -z "${LLM_API_BASE_URL:-}" ] && [ "${ENABLE_VLLM:-0}" = 1 ]; then
                say "  GPU ノード + vLLM (Qwen3-32B-FP8) をデプロイします (GPU 課金: g6e.2xlarge 約\$2.2/時間)"
                in_site "$site" "$SCRIPTS/aiagent.sh" vllm || return 1
            fi
            in_site "$site" "$SCRIPTS/aiagent.sh" deploy || return 1
            # deploy はイメージを作らない。無いものがあれば、ここでビルドする (無いと ImagePullBackOff のまま)
            local img missing=0
            for img in ai-agent-orchestrator mcp-server business-api; do
                if [ "$DRY_RUN" = 1 ] || ! oc_site "$site" get istag "$img:dev" -n ai-agent-platform &>/dev/null; then missing=1; fi
            done
            if [ "$missing" = 1 ]; then in_site "$site" "$SCRIPTS/aiagent.sh" build-agent || return 1; fi ;;
        gateway)
            # MCP の入口はインターネットに公開され、デフォルトのワイルドカード証明書 (秘密鍵を含む) をコピーするので、指定したときだけ作る
            if [ "${ENABLE_MCP_GATEWAY:-0}" != 1 ]; then warn "  ENABLE_MCP_GATEWAY!=1 のためスキップ (MCP の Gateway を作るときは ENABLE_MCP_GATEWAY=1)"; return 0; fi
            in_site "$site" "$SCRIPTS/connectivitylink.sh" setup || return 1
            in_site "$site" env COPY_DEFAULT_CERT=1 "$SCRIPTS/connectivitylink.sh" deploy || return 1 ;;
        # ---------------- redeploy ----------------
        skupper-retoken)
            if [ "$site" = DH ]; then
                in_site "$site" env SKUPPER_SITE=DH SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper retoken
            else
                in_site "$site" env SKUPPER_SITE="$site" "$SCRIPTS/ocpdeploy.sh" skupper retoken
            fi ;;
        rhdh-update)   in_site "$site" "$SCRIPTS/developer-hub.sh" update-plugin-21 ;;
        # ---------------- down ----------------
        # APAC の EC2 (クラスターの外にある) を終了する。残すと、課金が続く。記録 (.droneshop/gpu-llm.env) があるときだけ
        gpu-down)
            if [ ! -f "$(gpu_state_env)" ]; then say "  APAC の EC2 の記録がありません。何もしません"; return 0; fi
            if [ -z "$(gpu_aws_profile)" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
                warn "  APAC の EC2 の記録がありますが、AWS の認証情報 (SITE_DH_AWS_PROFILE か AWS_PROFILE) が無く、終了できません。課金が続きます: ./script/gpu-ec2-vllm.sh down"; return 0
            fi
            in_site "$site" env APPLY=1 STATE_DIR="$STATE_DIR" ${AWS_PROFILE:+AWS_PROFILE="$AWS_PROFILE"} \
                $( p="$(site_cfg DH AWS_PROFILE)"; [ -n "$p" ] && echo "AWS_PROFILE=$p" ) "$SCRIPTS/gpu-ec2-vllm.sh" down ;;
        yata-down)          in_site "$site" "$SCRIPTS/yata.sh" cleanup ;;
        gangi-down)         in_site "$site" "$SCRIPTS/gangi.sh" cleanup ;;
        console-down)       in_site "$site" "$SCRIPTS/datamesh-console.sh" cleanup ;;
        aiagent-down)       in_site "$site" "$SCRIPTS/aiagent.sh" cleanup ;;
        openmetadata-down)  in_site "$site" "$SCRIPTS/openmetadata.sh" cleanup ;;
        rhdh-down)          in_site "$site" "$SCRIPTS/developer-hub.sh" cleanup ;;
        dataproducts-down)  in_site "$site" "$SCRIPTS/ocpdeploy.sh" dataproducts cleanup ;;
        gitops-setup-down)  apps="$(site_apps "$site")"; in_site "$site" env GITOPS_APPS="$apps" "$SCRIPTS/gitops.sh" setup-down ;;
        cicd-down)
            # single は CI の Namespace が 1 つ。A・B・C をすべて消すときに、最後 (C) で 1 回だけ消す
            if [ "$TOPOLOGY" = single ] && { [ "$site" != C ] || ! { in_list A "$(selected_sites)" && in_list B "$(selected_sites)"; }; }; then
                say "  $site: CI の Namespace は 3 サイトで共有するため、残します"; return 0
            fi
            in_site "$site" "$SCRIPTS/ocpdeploy.sh" pipeline cleanup ;;
        skupper-down)
            if [ "$site" = DH ]; then
                in_site "$site" oc project "$RHDH_NS" || true
                in_site "$site" env SKUPPER_NAMESPACE="$RHDH_NS" "$SCRIPTS/ocpdeploy.sh" skupper cleanup
            else
                in_site "$site" oc project "$(site_ns "$site")" || true
                in_site "$site" "$SCRIPTS/ocpdeploy.sh" skupper cleanup
            fi ;;
        platform-down)      in_site "$site" "$SCRIPTS/ocpdeploy.sh" cleanup ;;
        # ---------------- stop / start ----------------
        stop)  scale_apps "$site" stop ;;
        start) scale_apps "$site" start ;;
        *) echo "未知のステージ: $stage" >&2; return 1 ;;
    esac
}

# 工場デモのサイト間の接続と準備。他サイトのレジストリの URL は、ここで調べて渡す
factory_stage() {
    local action="$1" site="$2" dc="" factory="" backoffice=""
    if [ "$action" = link ] && [ "$DRY_RUN" != 1 ]; then
        case "$site" in
            F) backoffice="$(apicurio_url_of B)" || { warn "  F: B のレジストリの URL を取得できません"; return 1; } ;;
            B) dc="$(apicurio_url_of A)" || { warn "  B: A のレジストリの URL を取得できません"; return 1; }
               factory="$(apicurio_url_of "$FACTORY_SITE")" || { warn "  B: 工場 ($FACTORY_SITE) のレジストリの URL を取得できません"; return 1; } ;;
            A) backoffice="$(apicurio_url_of B)" || { warn "  A: B のレジストリの URL を取得できません"; return 1; }
               factory="$(apicurio_url_of "$FACTORY_SITE")" || { warn "  A: 工場 ($FACTORY_SITE) のレジストリの URL を取得できません"; return 1; } ;;
        esac
    fi
    in_site "$site" env ASSUME_YES=1 FACTORY_SITE="$FACTORY_SITE" DC_REGISTRY_URL="$dc" FACTORY_REGISTRY_URL="$factory" \
        BACKOFFICE_REGISTRY_URL="$backoffice" "$SCRIPTS/factory-demo.sh" "$action" --site "$site" --apply
}

# RHDH が参照する A/B/C の SA トークンを更新 (developer-hub.sh system-token をサイト別 kubeconfig で実行)
rhdh_site_env() {
    local s extra=""
    for s in A B C; do
        in_list "$s" "$(selected_sites)" || continue
        [ -n "$(site_cfg "$s" API)" ] || continue
        extra="$extra SITE_KUBECONFIG_$s=$(site_kc "$s") SITE_DOMAIN_$s=$(site_domain "$s")"
    done
    echo "$extra"
}
rhdh_system_token() {
    local dh="$1" extra
    extra="$(rhdh_site_env)"
    if [ -z "$extra" ]; then warn "  A/B/C が対象外のため system-token をスキップ"; return 0; fi
    # shellcheck disable=SC2086
    in_site "$dh" env $extra "$SCRIPTS/developer-hub.sh" system-token
}

# アプリ名 → Deployment 名
# web の E2E テストが注文を処理させるアプリ (A の counter、B の qdca10 など) が動くまで待つ。
# 上限を超えたら、警告して進む (テストが失敗しても、品質ゲートが自動リリースを止めるだけ)
wait_web_dependencies() {
    [ "$DRY_RUN" != 1 ] || { cmd "  [dry-run] counter、qdca10、qdca10pro、inventory の配備を待ちます"; return 0; }
    local limit="${WEB_WAIT_SECONDS:-1800}" every="${WEB_WAIT_INTERVAL:-15}" waited=0 s app n left
    while :; do
        left=""
        for s in A B; do
            for app in $(site_apps "$s"); do
                case "$app" in counter|qdca10|qdca10pro|inventory) ;; *) continue ;; esac
                n="$(oc_site "$s" get deployment "$(deploy_name_of "$app")" -n "$(site_ns "$s")" -o 'jsonpath={.status.availableReplicas}' 2>/dev/null)"
                [ "${n:-0}" -ge 1 ] 2>/dev/null || left="$left $app($s)"
            done
        done
        [ -n "$left" ] || return 0
        if [ "$waited" -ge "$limit" ]; then warn "  ${limit} 秒たっても動かないアプリがあります:$left。web はこのまま作ります (テストが失敗するかもしれません)"; return 0; fi
        say "  web の前に、配備を待っています:$left (${waited} 秒)"
        sleep "$every"; waited=$((waited+every))
    done
}
deploy_name_of() { case "$1" in homeofficebackend) echo homeoffice-backend ;; *) echo "$1" ;; esac; }

scale_apps() {
    local site="$1" action="$2" ns names app d replicas
    if [ "$site" = DH ]; then ns="$RHDH_NS"; names="backstage-developer-hub"
    else
        ns="$(site_ns "$site")"; names=""
        for app in $(site_apps "$site"); do names="$names $(deploy_name_of "$app")"; done
    fi
    for d in $names; do
        if [ "$DRY_RUN" = 1 ]; then cmd "  [dry-run] ($site) $action deployment/$d -n $ns"; continue; fi
        oc_site "$site" get deployment "$d" -n "$ns" &>/dev/null || { warn "  $site: deployment/$d なし"; continue; }
        if [ "$action" = stop ]; then
            replicas="$(oc_site "$site" get deployment "$d" -n "$ns" -o jsonpath='{.spec.replicas}')"
            if [ "${replicas:-0}" -gt 0 ]; then
                oc_site "$site" annotate deployment "$d" -n "$ns" "droneshop.io/stopped-replicas=$replicas" --overwrite >/dev/null
                oc_site "$site" scale deployment "$d" -n "$ns" --replicas=0
            else
                echo "  $site: $d は既に 0"
            fi
        else
            replicas="$(oc_site "$site" get deployment "$d" -n "$ns" -o jsonpath='{.metadata.annotations.droneshop\.io/stopped-replicas}')"
            if [ -n "$replicas" ]; then
                oc_site "$site" scale deployment "$d" -n "$ns" --replicas="$replicas"
                oc_site "$site" annotate deployment "$d" -n "$ns" droneshop.io/stopped-replicas- >/dev/null
            else
                echo "  $site: $d は stop されていません (スキップ)"
            fi
        fi
    done
}

# ----------------------------------------------------------------------------
# Secret の確認/作成 (script/secrets.sh)。全サイトの kubeconfig を渡し、secrets.sh が各クラスターを直接読む
run_secrets() {
    local mode="$1" s args=() envs=()
    for s in $ALL_SITES; do envs+=("SITE_KUBECONFIG_$s=$(site_kc "$s")"); done
    [ -n "$OPT_SITES" ] && args+=(--site "$(echo "$OPT_SITES" | tr ' ' ',')")
    [ -n "$OPT_ONLY" ] && [ "$CMD" = secrets ] && args+=(--only "$(echo "$OPT_ONLY" | tr ' ' ',')")
    [ -n "$OPT_ROTATE" ] && args+=(--rotate "$(echo "$OPT_ROTATE" | tr ' ' ',')")
    [ "$DRY_RUN" = 1 ] && args+=(--dry-run)
    env "${envs[@]}" "$SCRIPTS/secrets.sh" "$mode" ${args[@]+"${args[@]}"}
}

# 実行計画: "stage:サイト指定" の並び。ALL=対象全サイト / KC=KEYCLOAK_SITES
# ----------------------------------------------------------------------------
PLAN_UP="login:ALL disk:ALL monitoring:ALL operators:ALL rhdh-setup:DH keycloak:KC platform:A,B,C factory-platform:F registry-rules:A,B,C,F skupper-issue:A,B,C skupper-link:A,B,C skupper-dh:DH config:A,B,C factory-link:F,B,A gitops-setup:A,B,C,F cicd:A,B,C,F dataproducts:A,B,C cicd-web:A factory-prepare:B,A,F,C rhdh-deploy:DH openmetadata:DH openmetadata-register:DH console:DH gangi:DH yata:DH gpu:DH aiagent:DH gateway:DH secrets:DH automation:A,B,C,DH factory-enable:B,A gitops:DH"
# テスト用: 計画を差し替える (Runner が PLAN_UP の行を読むので、PLAN_UP の定義自体は、書き換えない)
[ -n "${DRONESHOP_TEST_PLAN:-}" ] && PLAN_UP="$DRONESHOP_TEST_PLAN"
PLAN_DOWN="gpu-down:DH aiagent-down:DH yata-down:DH gangi-down:DH console-down:DH openmetadata-down:DH rhdh-down:DH dataproducts-down:A,B,C gitops-setup-down:A,B,C,F cicd-down:A,B,C,F skupper-down:DH,A,B,C,F platform-down:A,B,C,F"
PLAN_STOP="stop:ALL"
PLAN_UPDATE_APPS="console:DH gangi:DH yata:DH"   # quay.io のイメージのアプリだけを配備し直す
PLAN_START="start:ALL"

# ----------------------------------------------------------------------------
# 実行の進み具合・時間・二重実行の防止・タイムアウト
# ----------------------------------------------------------------------------
fmt_dur() { local t="${1:-0}"; printf '%d:%02d' $((t/60)) $((t%60)); }

# 機械が読める 1 行: @@STAGE <時刻> <ステージ> <サイト> <start|ok|fail|timeout> <秒>
# 常に、実行ごとのファイル ($LOG_DIR/<時刻>.stages) に書く。画面にも出すのは STAGE_MARKERS=1 のとき (画面や通知が読む用)
stage_mark() { # stage site state secs
    local line="@@STAGE $(date +%s) $1 $2 $3 ${4:-0}"
    [ -n "${STAGES_FILE:-}" ] && printf '%s\n' "$line" >> "$STAGES_FILE"
    [ "${STAGE_MARKERS:-0}" = 1 ] && printf '%s\n' "$line"
    return 0
}

# ステージの上限 (秒)。STAGE_TIMEOUT_<ステージ名の大文字 _ 区切り> > STAGE_TIMEOUT (既定 3600)。0 は無制限。
# gpu / aiagent は、中で待ち時間を持つので、既定では打ち切らない
stage_timeout() {
    local v="STAGE_TIMEOUT_$(echo "$1" | tr 'a-z-' 'A-Z_')"
    if [ -n "${!v:-}" ]; then echo "${!v}"; return; fi
    case "$1" in gpu|aiagent) echo "${STAGE_TIMEOUT_LONG:-0}"; return ;; esac
    echo "${STAGE_TIMEOUT:-3600}"
}

kill_tree() { # pid (子孫を先に止める)
    local c; for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done
    kill -TERM "$1" 2>/dev/null || true
}

# サイトごとのロック。同じサイトへの実行が動いている間は、次の実行を止める (異常終了の残りは、PID で判定して回収)
LOCKED_SITES=""
lock_sites() {
    local site d pid
    mkdir -p "$STATE_DIR"
    for site in $1; do
        d="$STATE_DIR/lock-$site"
        if ! mkdir "$d" 2>/dev/null; then
            pid="$(cat "$d/pid" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                unlock_sites
                die "site=$site は、別の実行 (PID $pid) が使っています。終わってから実行してください ($(cat "$d/cmd" 2>/dev/null))"
            fi
            warn "  site=$site の古いロックを回収しました (PID ${pid:-不明} は、もう動いていません)"
            command rm -rf "$d"; mkdir "$d" || die "site=$site のロックを作れません: $d"
        fi
        echo "$$" > "$d/pid"; echo "droneshop.sh $CMD" > "$d/cmd"
        LOCKED_SITES="$LOCKED_SITES $site"
    done
}
unlock_sites() {
    local site
    for site in $LOCKED_SITES; do command rm -rf "$STATE_DIR/lock-$site"; done
    LOCKED_SITES=""
}

# ステージを、上限つきで動かす。ログは $4 に残し、画面にも出す。戻り値: ステージの終了コード (上限で打ち切ったら 124)
run_stage_limited() { # stage site limit log
    local stage="$1" site="$2" limit="$3" log="$4" rc marker wd self
    self="$(exec sh -c 'echo $PPID')"   # このシェル。並行実行では $$ (親) と違う
    marker="$(mktemp "${TMPDIR:-/tmp}/droneshop-timeout.XXXXXX")"; command rm -f "$marker"
    if [ "$limit" -gt 0 ] 2>/dev/null; then
        (
            me="$(sh -c 'echo $PPID')"   # この監視自身の PID (bash 3.2 に BASHPID は無い)
            sleep "$limit"
            : > "$marker"
            for c in $(pgrep -P "$self" 2>/dev/null); do
                [ "$c" = "$me" ] && continue
                case "$(ps -o args= -p "$c" 2>/dev/null)" in tee\ *|*log-stamp.py*) continue ;; esac
                kill_tree "$c"
            done
        ) &
        wd=$!
    fi
    ( do_stage "$stage" "$site" ) 2>&1 | redact | python3 -I -u "$SCRIPTS/lib/log-stamp.py" "${log%.log}.timed.log" | tee "$log"
    rc=${PIPESTATUS[0]}
    if [ -n "${wd:-}" ]; then kill_tree "$wd"; wait "$wd" 2>/dev/null; fi
    if [ -e "$marker" ]; then command rm -f "$marker"; echo "⏱ ステージ '$stage' (site=$site) は、上限 ${limit} 秒を超えたので、打ち切りました (STAGE_TIMEOUT_$(echo "$stage" | tr 'a-z-' 'A-Z_') か STAGE_TIMEOUT で変えられます)" | tee -a "$log"; return 124; fi
    return "$rc"
}

# 実行の記録 (.droneshop/runs/<時刻>.json): 誰が何を・どの Git の版で・結果がどうだったか。値は秘密を含まない (script/lib/run-record.py)
record_run() { # result rc
    [ "$DRY_RUN" = 1 ] && return 0
    RUN_ROOT="$ROOT_DIR" RUN_STARTED="${RUN_T0:-$(date +%s)}" RUN_SITES="$(selected_sites)" RUN_TAG="${DRONESHOP_RUN_TAG:-}" RUN_VARS="${DRONESHOP_RUN_VARS:-}" RUN_SECRETS="${SECRET_NAMES# }" \
        python3 -I "$SCRIPTS/lib/run-record.py" write "$STATE_DIR" "$RUN_TS" "$1" "$2" "$CMD" ${OPT_SITES:+--site "$(echo "$OPT_SITES" | tr ' ' ',')"} ${OPT_ONLY:+--only "$(echo "$OPT_ONLY" | tr ' ' ',')"} ${OPT_SKIP:+--skip "$(echo "$OPT_SKIP" | tr ' ' ',')"} ${OPT_FROM:+--from "$OPT_FROM"} 2>/dev/null || true
}

# 1 つのステージを、サイトごとに並行して動かす。画面の行には [サイト] を付ける。失敗があれば、全サイトの終了を待ってから、最初の終了コードを返す
PAR_PIDS=""
kill_parallel() { local p; for p in $PAR_PIDS; do kill_tree "$p"; done; PAR_PIDS=""; }
run_parallel() { # stage ts idx total sites...
    local stage="$1" ts="$2" idx="$3" total="$4" site dir n rc first=0 p; shift 4
    dir="$(mktemp -d "${TMPDIR:-/tmp}/droneshop-par.XXXXXX")"
    n="$idx"
    for site in "$@"; do n=$((n+1)); say "━━ [$stage] site=$site (${n}/${total}) ∥ ━━"; done
    n="$idx"
    for site in "$@"; do
        n=$((n+1))
        (
            log="$LOG_DIR/$ts-$stage-$site.log"; t0=$(date +%s)
            stage_mark "$stage" "$site" start 0
            run_stage_limited "$stage" "$site" "$(stage_timeout "$stage")" "$log" | while IFS= read -r line || [ -n "$line" ]; do printf '[%s] %s\n' "$site" "$line"; done
            rc=${PIPESTATUS[0]}; dur=$(( $(date +%s) - t0 ))
            case "$rc" in
                0)   stage_mark "$stage" "$site" ok "$dur"; ok "✓ [$stage] site=$site $(fmt_dur "$dur") (${n}/${total})" ;;
                124) stage_mark "$stage" "$site" timeout "$dur" ;;
                *)   stage_mark "$stage" "$site" fail "$dur" ;;
            esac
            echo "$rc $dur $n" > "$dir/$site"
        ) < /dev/null &
        PAR_PIDS="$PAR_PIDS $!"
    done
    for p in $PAR_PIDS; do wait "$p"; done
    PAR_PIDS=""
    PAR_TIMINGS=""
    for site in "$@"; do
        read -r rc dur n < "$dir/$site" 2>/dev/null || { rc=1; dur=0; n=0; }
        if [ "$rc" = 0 ]; then
            PAR_TIMINGS="$PAR_TIMINGS
      $(printf '%-18s %-3s %s' "$stage" "$site" "$(fmt_dur "$dur")")"
        else
            [ "$first" != 0 ] || first="$rc"
            echo
            err "✗ ステージ '$stage' (site=$site) が失敗しました (exit ${rc}、$(fmt_dur "$dur")、${n}/${total} 番目)"
            warn "  ログ: $LOG_DIR/$ts-$stage-$site.log"
            warn "  ログの末尾:"
            tail -n 8 "$LOG_DIR/$ts-$stage-$site.log" 2>/dev/null | sed 's/^/    | /' >&2
        fi
    done
    command rm -rf "$dir"
    return "$first"
}

stage_names() { local e; for e in $1; do echo -n "${e%%:*} "; done; echo; }

# Console・Gangi・Yata のイメージをビルドして quay.io にアップロードする (playbooks/publish-apps.yml)。クラスタは使わない
cmd_publish_apps() {
    local s apps="" check=0 c="${DATAMESH_CONSOLE_VERSION:-latest}" g="${GANGI_VERSION:-latest}" y="${YATA_VERSION:-latest}"
    for s in console gangi yata; do
        if { [ -z "$OPT_ONLY" ] || in_list "$s" "$OPT_ONLY"; } && ! in_list "$s" "$OPT_SKIP"; then apps="$apps${apps:+,}$s"; fi
    done
    [ -n "$apps" ] || die "アップロードの対象がありません (console・gangi・yata から選びます)"
    [ "$DRY_RUN" != 1 ] || check=1
    say "quay.io へアップロード: $apps  (タグ console=$c gangi=$g yata=$y)$([ "$check" = 1 ] && echo ' (確認だけ)')"
    # Runner のコンテナには podman が無いので、Mac 側の受け付け役に頼む
    if [ "${PUBLISH_VIA_AGENT:-}" = 1 ] || { [ -z "${PUBLISH_VIA_AGENT:-}" ] && [ -f /run/.containerenv ] && ! command -v podman >/dev/null 2>&1; }; then
        python3 -I "$SCRIPTS/publish-agent.py" request "$STATE_DIR/publish-agent" "$apps" "$c" "$g" "$y" "$check"
    else
        local args=(-e "apps=$apps" -e "console_tag=$c" -e "gangi_tag=$g" -e "yata_tag=$y")
        [ "$check" != 1 ] || args+=(--check)
        ( cd "$ROOT_DIR" && ansible-playbook playbooks/publish-apps.yml "${args[@]}" )
    fi
}

run_plan() {
    if [ "$TOPOLOGY" = single ]; then
        case "$CMD" in up|down|redeploy) check_single_config ;; esac
        [ "$CMD" != up ] || warn "TOPOLOGY=single では、Console の受け入れ検査の定義は配備しません"
    fi
    local plan="$1" entry stage spec sites site rc log started=0 ts n_run=0 n_skip=0 done_list=""
    local total=0 idx=0 t0 t1 run_t0 dur limit lock_list="" timings=""
    ts="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$LOG_DIR"
    STAGES_FILE="$LOG_DIR/$ts.stages"; RUN_TS="$ts"; RUN_T0=$(date +%s)

    if [ -n "$OPT_FROM" ] && ! in_list "$OPT_FROM" "$(stage_names "$plan")"; then
        die "--from に指定したステージ '$OPT_FROM' はこの計画にありません: $(stage_names "$plan")"
    fi
    [ -n "$OPT_FROM" ] || started=1

    # 実行する (ステージ × サイト) の数と、ロックするサイトを先に数える
    for entry in $plan; do
        stage="${entry%%:*}"; spec="${entry#*:}"
        [ -n "$OPT_FROM" ] && { [ "$started" = 0 ] && [ "$stage" = "$OPT_FROM" ] && started=1; [ "$started" = 1 ] || continue; }
        if [ -n "$OPT_ONLY" ] && ! in_list "$stage" "$OPT_ONLY"; then continue; fi
        if [ -n "$OPT_SKIP" ] && in_list "$stage" "$OPT_SKIP"; then continue; fi
        for site in $(expand_spec "$spec"); do
            total=$((total+1)); in_list "$site" "$lock_list" || lock_list="$lock_list $site"
        done
    done
    started=0; [ -n "$OPT_FROM" ] || started=1
    if [ "$DRY_RUN" != 1 ] && [ -n "$lock_list" ]; then
        lock_sites "$lock_list"
        trap 'unlock_sites; cleanup_keychain' EXIT
        trap 'kill_parallel; record_run stopped 130; unlock_sites; cleanup_keychain; exit 130' INT TERM
    fi
    # AWS を使う構築 (ディスク拡張、GPU) は、時計がずれていると途中で認証に失敗するので、始める前に確かめる
    if [ "$CMD" = up ] && [ "$DRY_RUN" != 1 ] && [ -z "${DRONESHOP_TEST_PLAN:-}" ] && { [ -n "${DISK_SIZE_GB:-}" ] || [ "$ENABLE_GPU" = 1 ]; }; then
        . "$SCRIPTS/lib/clock-check.sh"; clock_skew_check || die "時計を合わせてから、実行してください"
    fi
    run_t0=$(date +%s)

    # cicd-web が、この実行で走るときだけ、cicd は web を後に回す (--only cicd などでは、cicd が web も作る)
    DEFER_WEB=0
    if in_list cicd-web "$(stage_names "$plan")" \
        && { [ -z "$OPT_ONLY" ] || in_list cicd-web "$OPT_ONLY"; } && ! in_list cicd-web "$OPT_SKIP"; then DEFER_WEB=1; fi

    for entry in $plan; do
        stage="${entry%%:*}"; spec="${entry#*:}"
        [ "$started" = 0 ] && [ "$stage" = "$OPT_FROM" ] && started=1
        [ "$started" = 1 ] || continue
        if [ -n "$OPT_ONLY" ] && ! in_list "$stage" "$OPT_ONLY"; then continue; fi
        if [ -n "$OPT_SKIP" ] && in_list "$stage" "$OPT_SKIP"; then continue; fi

        sites="$(expand_spec "$spec")"
        [ -n "$sites" ] || continue

        if [ "$PARALLEL" = 1 ] && [ "$DRY_RUN" != 1 ] && in_list "$stage" "$PARALLEL_STAGES" && [ "$(echo $sites | wc -w)" -gt 1 ]; then
            in_list "$stage" "$done_list" || done_list="$done_list $stage"
            local group groups=("$sites")
            if in_list "$stage" "$PARALLEL_FIRST_STAGES"; then
                set -- $sites; local first_site="$1"; shift; groups=("$first_site" "$*")
            fi
            for group in "${groups[@]}"; do
                run_parallel "$stage" "$ts" "$idx" "$total" $group; rc=$?
                for site in $group; do idx=$((idx+1)); n_run=$((n_run+1)); done
                timings="$timings$PAR_TIMINGS"
                [ "$rc" = 0 ] || break
            done
            if [ "$rc" -ne 0 ]; then
                [ -n "$timings" ] && warn "  ここまでの所要時間:$timings"
                warn "  原因を解消後、ここから再開できます:"
                warn "    ./droneshop.sh $CMD --from $stage${OPT_SITES:+ --site $(echo "$OPT_SITES" | tr ' ' ',')}"
                if [ "$rc" = 124 ]; then record_run timeout "$rc"; else record_run fail "$rc"; fi
                exit "$rc"
            fi
            continue
        fi

        for site in $sites; do
            idx=$((idx+1))
            say "━━ [$stage] site=$site (${idx}/${total}) ━━"
            n_run=$((n_run+1)); in_list "$stage" "$done_list" || done_list="$done_list $stage"
            log="$LOG_DIR/$ts-$stage-$site.log"
            t0=$(date +%s)
            if [ "$DRY_RUN" = 1 ]; then
                do_stage "$stage" "$site"; rc=$?
            else
                stage_mark "$stage" "$site" start 0
                limit="$(stage_timeout "$stage")"
                run_stage_limited "$stage" "$site" "$limit" "$log"; rc=$?
            fi
            t1=$(date +%s); dur=$((t1-t0))
            if [ "$rc" -ne 0 ]; then
                [ "$DRY_RUN" = 1 ] || { if [ "$rc" = 124 ]; then stage_mark "$stage" "$site" timeout "$dur"; else stage_mark "$stage" "$site" fail "$dur"; fi; }
                echo
                err "✗ ステージ '$stage' (site=$site) が失敗しました (exit ${rc}、$(fmt_dur "$dur")、${idx}/${total} 番目)"
                if [ "$DRY_RUN" != 1 ]; then
                    warn "  ログ: $log"
                    warn "  ログの末尾:"
                    tail -n 8 "$log" 2>/dev/null | sed 's/^/    | /' >&2
                    [ -n "$timings" ] && warn "  ここまでの所要時間:$timings"
                fi
                warn "  原因を解消後、ここから再開できます:"
                warn "    ./droneshop.sh $CMD --from $stage${OPT_SITES:+ --site $(echo "$OPT_SITES" | tr ' ' ',')}"
                if [ "$rc" = 124 ]; then record_run timeout "$rc"; else record_run fail "$rc"; fi
                exit "$rc"
            fi
            if [ "$DRY_RUN" != 1 ]; then
                stage_mark "$stage" "$site" ok "$dur"
                timings="$timings
      $(printf '%-18s %-3s %s' "$stage" "$site" "$(fmt_dur "$dur")")"
                ok "✓ [$stage] site=$site $(fmt_dur "$dur") (${idx}/${total})"
            fi
        done
    done
    echo
    if [ "$DRY_RUN" = 1 ]; then
        ok "dry-run の結果: ステージ ${done_list:+$(echo $done_list | wc -w | tr -d ' ')} 個 (サイト別に延べ ${n_run} 回) の計画を、すべて確認しました。失敗: 0"
        say "  何も実行していません。警告は、上のオレンジの行です (実行時に必要な設定や、後で決める項目)。実行するには、--dry-run を外してください"
    else
        ok "完了: $CMD (ステージ $(echo $done_list | wc -w | tr -d ' ') 個、サイト別に延べ ${n_run} 回、合計 $(fmt_dur $(( $(date +%s) - run_t0 ))))"
        say "  ステージごとの所要時間:$timings"
        say "  進み具合の記録: $STAGES_FILE"
        if [ "${VERIFY_AFTER:-1}" = 1 ] && [ "$CMD" = up ] && [ -z "$OPT_ONLY" ] && [ -z "${DRONESHOP_TEST_PLAN:-}" ]; then
            cmd_verify || warn "  起動に時間がかかるアプリは、少し待って ./droneshop.sh verify で確かめ直せます (VERIFY_AFTER=0 で、この確認を省く)"
        fi
        record_run ok 0   # 起動確認 (.verify) のあとに残す。記録に、起動確認の結果と、Route の URL が入る
    fi
}

# ----------------------------------------------------------------------------
# verify (起動確認。読み取りだけ)
# ----------------------------------------------------------------------------
# サイトごとに、Deployment が揃っているか (準備できた数 = 望む数。0 台は「停止中」)、Route が応答するか (HTTP。401/403/302 も「応答あり」。000 と 5xx は NG) を確かめる。
# 結果は、画面と、`.droneshop/logs/<時刻>.verify` (@@VERIFY <時刻> <サイト> <deploy|route|data> <名前> <ok|ng|stopped> <詳細>) に出す。NG があれば 1
verify_namespaces() { if [ "$1" = DH ]; then echo "$RHDH_NS openmetadata datamesh-console"; else site_ns "$1"; fi; }
cmd_verify() {
    local site ns line name want ready host code n_ok=0 n_ng=0 n_stop=0 vf="" out
    [ "$DRY_RUN" = 1 ] || { mkdir -p "$LOG_DIR"; vf="$LOG_DIR/${RUN_TS:-$(date +%Y%m%d-%H%M%S)}.verify"; }
    vmark() { [ -n "$vf" ] && printf '@@VERIFY %s %s\n' "$(date +%s)" "$*" >> "$vf"; return 0; }
    for site in $(selected_sites); do
        echo; say "━━ 起動確認 site=$site ━━"
        if ! oc_site "$site" whoami &>/dev/null; then err "  未ログイン (./droneshop.sh login --site $site)"; n_ng=$((n_ng+1)); vmark "$site login - ng 未ログイン"; continue; fi
        for ns in $(verify_namespaces "$site"); do
            out="$(oc_site "$site" get deploy -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name} {.spec.replicas} {.status.readyReplicas}{"\n"}{end}' 2>/dev/null)" || out=""
            while read -r name want ready; do
                [ -n "$name" ] || continue
                ready="${ready:-0}"
                if [ "${want:-0}" = 0 ]; then n_stop=$((n_stop+1)); echo "  - $ns/$name: 停止中 (replicas=0)"; vmark "$site deploy $ns/$name stopped replicas=0"
                elif [ "$ready" = "$want" ]; then n_ok=$((n_ok+1)); ok "  ✓ $ns/$name: $ready/$want"; vmark "$site deploy $ns/$name ok $ready/$want"
                else n_ng=$((n_ng+1)); err "  ✗ $ns/$name: $ready/$want が準備できています"; vmark "$site deploy $ns/$name ng $ready/$want"; fi
            done <<<"$out"
            out="$(oc_site "$site" get route -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name} {.spec.host} {.spec.tls.termination}{"\n"}{end}' 2>/dev/null)" || out=""
            while read -r name host tls; do
                [ -n "$name" ] && [ -n "$host" ] || continue
                local scheme=https crc
                [ -n "$tls" ] || scheme=http     # TLS の設定が無い route は、平文の HTTP だけ。https で呼ぶと、ルーターが 503 を返す
                code="$(curl -sk -m 8 -o /dev/null -w '%{http_code}' "$scheme://$host/" 2>/dev/null)"; crc=$?
                [ -n "$code" ] || code=000
                if [ "$tls" = passthrough ] && [ "$code" = 000 ] && { [ "$crc" = 56 ] || [ "$crc" = 52 ]; }; then
                    # passthrough の route (Skupper のルーターなど) は、HTTP ではなく AMQP。TLS で繋がり、HTTP の応答が無いのが、正常
                    n_ok=$((n_ok+1)); ok "  ✓ route $ns/$name: TLS 接続 OK (passthrough。HTTP の応答は無い)"; vmark "$site route $ns/$name ok TLS-passthrough $host"
                    continue
                fi
                case "$code" in
                    000|5??) n_ng=$((n_ng+1)); err "  ✗ route $ns/$name: HTTP $code ($scheme://$host/)"; vmark "$site route $ns/$name ng HTTP-$code $host" ;;
                    *)       n_ok=$((n_ok+1)); ok "  ✓ route $ns/$name: HTTP $code"; vmark "$site route $ns/$name ok HTTP-$code $host" ;;
                esac
            done <<<"$out"
        done
        # Argo CD: Git と合っていない (OutOfSync)・比較できない Application がないか
        out="$(oc_site "$site" get applications.argoproj.io -n openshift-gitops -o json 2>/dev/null \
            | python3 -I "$SCRIPTS/lib/argocd-state.py" 2>/dev/null)" || out=""
        while read -r name state detail; do
            [ -n "$name" ] || continue
            if [ "$state" = ok ]; then n_ok=$((n_ok+1)); ok "  ✓ Argo CD $name: $detail"
            else n_ng=$((n_ng+1)); err "  ✗ Argo CD $name: $detail"; vmark "$site argocd $name ng $name: $detail"; fi
        done <<<"$out"
        # データプロダクト: 書き込み先のテーブルがあり、ジョブが RUNNING か
        [ "$site" = DH ] && continue
        out="$(KUBECONFIG="$(site_kc "$site")" DEMO_NS="$(site_ns "$site")" "$SCRIPTS/dataproducts-seed.sh" check "$site" 2>/dev/null)" \
            || out="table (確認できない) ng"
        while read -r kind name; do
            [ -n "$kind" ] || continue
            local state="${name##* }" label=テーブル; name="${name% *}"
            [ "$kind" = job ] && label=ジョブ
            [ "$kind" = column ] && label=列
            if [ "$state" = ok ]; then n_ok=$((n_ok+1)); ok "  ✓ $label $name"
            else n_ng=$((n_ng+1)); err "  ✗ $label $name: $([ "$kind" = job ] && echo "動いていません" || echo "ありません")"; fi
            vmark "$site data $kind/${name// /_} $state $label"
        done <<<"$out"
    done
    echo
    if [ "$n_ng" = 0 ]; then ok "起動確認: すべて OK (確認 $n_ok 件、停止中 $n_stop 件)"; else err "起動確認: NG が $n_ng 件あります (OK $n_ok 件、停止中 $n_stop 件)"; fi
    [ -n "$vf" ] && say "  記録: $vf"
    [ "$n_ng" = 0 ]
}

# ----------------------------------------------------------------------------
# status
# ----------------------------------------------------------------------------
cmd_status() {
    local site sites ns; sites="$(selected_sites)"
    for site in $sites; do
        echo; say "━━ site=$site ($(site_cfg "$site" API)) ━━"
        ns="$(site_ns "$site")"
        if ! oc_site "$site" whoami &>/dev/null; then warn "  未ログイン (./droneshop.sh login --site $site)"; continue; fi
        if [ "$site" = DH ]; then
            echo "[RHDH]";        oc_site "$site" get deploy -n "$RHDH_NS" 2>&1 | sed 's/^/  /'
            echo "[OpenMetadata]"; oc_site "$site" get pods -n openmetadata --no-headers 2>/dev/null | awk '{print "  "$1" "$3}' | head -15
            echo "[Skupper]";     skupper_status DH "$RHDH_NS"
        else
            echo "[Apps]";        oc_site "$site" get deploy -n "$ns" 2>&1 | sed 's/^/  /'
            echo "[Kafka]";       oc_site "$site" get kafka,kafkamirrormaker2 -n "$ns" 2>&1 | sed 's/^/  /'
            echo "[Flink]";       oc_site "$site" get flinkdeployment -n "$ns" 2>&1 | sed 's/^/  /'
            echo "[Pipelines]";   oc_site "$site" get pipelinerun -n "$CICD_NS" --sort-by=.metadata.creationTimestamp 2>&1 | tail -5 | sed 's/^/  /'
            echo "[Skupper]";     skupper_status "$site" "$ns"
            echo "[Not Running]"; oc_site "$site" get pods -n "$ns" --no-headers 2>/dev/null \
                                    | awk '$3!="Running" && $3!="Completed" {print "  "$1" "$3}' | head -15
        fi
    done
}

# ----------------------------------------------------------------------------
# overview: 4 サイトの一覧 (接続・OpenShift の版・アプリの数・最後に適用した Git の版・verify の結果)。ログインしていなくても動く (未ログインと表示)
# ----------------------------------------------------------------------------
cmd_overview() {
    local site ns ver ready total last sha vr
    last="$(ls -1 "$STATE_DIR"/runs/*.json 2>/dev/null | tail -1)"
    sha="-"; [ -n "$last" ] && sha="$(python3 -I -c "import json,sys;r=json.load(open(sys.argv[1]));g=r['git'].get('quarkusdroneshop-ansible',{});print(r['id'][4:8]+'-'+r['id'][9:13]+' '+g.get('sha','-')+('*' if g.get('dirty') else '')+' '+{'ok':'成功','fail':'失敗','timeout':'時間切れ','stopped':'中断'}.get(r['result'],r['result']))" "$last" 2>/dev/null || echo -)"
    vr="$(ls -1t "$LOG_DIR"/*.verify 2>/dev/null | head -1)"
    printf '%-4s %-8s %-10s %-10s\n' サイト 接続 OpenShift アプリ
    for site in $(selected_sites); do
        local conn="未ログイン" ver="-" apps="-"
        if oc_site "$site" whoami &>/dev/null; then
            conn="接続中"
            ver="$(oc_site "$site" get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)"; ver="${ver:--}"
            ns="$(site_ns "$site")"; [ "$site" = DH ] && ns="$RHDH_NS"
            read -r ready total < <(oc_site "$site" get deploy -n "$ns" --no-headers 2>/dev/null | awk '{split($2,a,"/"); r+=(a[1]==a[2]&&a[2]>0); t++} END{print r+0, t+0}')
            apps="${ready:-0}/${total:-0} 稼働"
        fi
        printf '%-4s %-8s %-10s %-10s\n' "$site" "$conn" "$ver" "$apps"
    done
    echo
    say "最後の実行: $sha"
    if [ -n "$vr" ]; then
        local ng; ng="$(grep -c ' NG ' "$vr" 2>/dev/null)"; say "最後の verify: $(basename "$vr" .verify) (NG ${ng:-0} 件)"
    else say "verify: まだ実行していません (./droneshop.sh verify)"; fi
}

# ----------------------------------------------------------------------------
# 1 クラスタに集約するとき、ノードが接続できるボリュームの数が足りるかを、構築の前に確かめる (読み取りだけ)。
# AWS の EBS は 1 ノード 25〜26 個が上限で、1 ノードのクラスタでは、途中の platform ステージで Pod が Pending のまま止まる。
# 数えるのは、Pod を置けるノードの上限の合計 (使用中の分は引かないので、途中からの再開でも同じ結果になる)。
# MIN_VOLUME_SLOTS: 必要な数 (既定 40。0 で確認しない)。上限を読めないとき (AWS 以外など) は、止めない
volume_slots() { # site -> 上限の合計。読めなければ、何も出さない
    { oc_site "$1" get nodes -o json 2>/dev/null; oc_site "$1" get csinode -o json 2>/dev/null; } | python3 -I -c '
import json, sys
d, t, i, docs = json.JSONDecoder(), sys.stdin.read().strip(), 0, []
while i < len(t):
    o, i = d.raw_decode(t, i); docs.append(o)
    while i < len(t) and t[i].isspace(): i += 1
if len(docs) != 2: sys.exit()
ok = {n["metadata"]["name"] for n in docs[0]["items"]
      if not n.get("spec", {}).get("unschedulable")
      and not any(x.get("effect") in ("NoSchedule", "NoExecute") for x in n.get("spec", {}).get("taints", []))}
c = [v["allocatable"]["count"] for n in docs[1]["items"] if n["metadata"]["name"] in ok
     for v in n.get("spec", {}).get("drivers") or []
     if v["name"] == "ebs.csi.aws.com" and v.get("allocatable", {}).get("count")]
if c: print(sum(c))
' 2>/dev/null
}
check_volume_slots() { # site
    local need="${MIN_VOLUME_SLOTS:-40}" have
    [ "$TOPOLOGY" = single ] && [ "$need" != 0 ] || return 0
    have="$(volume_slots "$1")"
    [ -n "$have" ] || { warn "  ボリュームの接続上限を読めないため、確認を飛ばします"; return 0; }
    if [ "$have" -lt "$need" ]; then
        err "ボリュームの接続枠が足りません: ノードの上限の合計は ${have} 個、1 クラスタ構成には ${need} 個以上が必要です"
        err "  worker ノードを増やすか、ノードの多いクラスタで作り直してください (MIN_VOLUME_SLOTS=0 で、この確認を省く)"
        return 1
    fi
    ok "  ボリュームの接続枠: ${have} 個 (必要: ${need} 個以上)"
}

# preflight: 実行の前に、接続と前提を確かめる (読み取りだけ。何も変更しない)。NG があれば exit 1
# ----------------------------------------------------------------------------
cmd_preflight() {
    local site api bad=0 v n sc first_site=""
    pf() { # ok|ng 説明
        if [ "$1" = ok ]; then ok "  ✓ $2"; else err "  ✗ $2"; bad=1; fi
    }
    for site in $(selected_sites); do
        echo; say "━━ preflight site=$site ━━"
        api="$(site_cfg "$site" API)"
        if [ -z "$api" ]; then pf ng "API の URL が設定されていません (SITE_${site}_API)"; continue; fi
        if curl -sk --max-time 8 -o /dev/null "$api/version"; then pf ok "API に届く ($api)"; else pf ng "API に届きません (VPN・ネットワークを確認): $api"; continue; fi
        if oc_site "$site" whoami &>/dev/null; then pf ok "ログイン済み ($(oc_site "$site" whoami 2>/dev/null))"; else pf ng "未ログイン (./droneshop.sh login --site $site)"; continue; fi
        v="$(oc_site "$site" get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)"
        if [ -n "$v" ]; then pf ok "OpenShift $v"; else pf ng "OpenShift の版を読めません"; fi
        if [ "$(oc_site "$site" auth can-i create subscriptions.operators.coreos.com -n openshift-operators 2>/dev/null)" = yes ]; then pf ok "権限: Operator を入れられる"; else pf ng "権限が足りません (cluster-admin が必要): oc auth can-i create subscriptions -n openshift-operators"; fi
        sc="$(oc_site "$site" get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}' 2>/dev/null)"
        if [ -n "$sc" ]; then pf ok "既定の StorageClass: $sc"; else pf ng "既定の StorageClass がありません"; fi
        n="$(oc_site "$site" get csv -A --no-headers 2>/dev/null | awk '$NF!="Succeeded"' | wc -l | tr -d ' ')"
        if [ "${n:-0}" = 0 ]; then pf ok "Operator はすべて Succeeded"; else pf ng "Succeeded でない Operator が ${n} 個あります (oc get csv -A)"; fi
        n="$(oc_site "$site" get nodes --no-headers 2>/dev/null | awk '$2!="Ready"' | wc -l | tr -d ' ')"
        if [ "${n:-0}" = 0 ]; then pf ok "ノードはすべて Ready"; else pf ng "Ready でないノードが ${n} 個あります"; fi
        if [ "$TOPOLOGY" = single ] && [ "$site" = "${first_site:=$site}" ]; then check_volume_slots "$site" || bad=1; fi
    done
    echo
    if [ "$bad" = 0 ]; then ok "preflight: すべて OK"; else err "preflight: NG があります。直してから実行してください"; exit 1; fi
}

# ----------------------------------------------------------------------------
# doctor
# ----------------------------------------------------------------------------
cmd_doctor() {
    local t miss=0 site
    say "前提ツール"
    for t in oc skupper podman helm kustomize tkn figlet jq python3 curl; do
        if command -v "$t" >/dev/null 2>&1; then echo "  ✓ $t"
        elif [ "$t" = figlet ]; then echo "  - $t  (未インストール。見出しの飾りだけ。無くても動く)"
        else echo "  ✗ $t  (未インストール)"; miss=1; fi
    done
    command -v gh >/dev/null 2>&1 && echo "  ✓ gh (GITHUB_TOKEN 自動取得に利用)" || echo "  - gh なし (GITHUB_TOKEN は clusters.env か入力)"
    if command -v podman >/dev/null 2>&1; then
        podman info >/dev/null 2>&1 && echo "  ✓ podman が応答" || { echo "  ✗ podman machine が起動していません (podman machine start)"; miss=1; }
    fi
    echo; say "設定: $CONFIG_FILE"
    [ -f "$CONFIG_FILE" ] && echo "  ✓ あり" || { echo "  ✗ なし → cp clusters.env.example clusters.env して編集"; miss=1; }
    echo; say "クラスタ"
    for site in $(selected_sites); do
        printf '  %-3s api=%s auth=%s ' "$site" "$( [ -n "$(site_cfg "$site" API)" ] && echo set || echo MISSING)" \
            "$( { [ -n "$(site_cfg "$site" KUBECONFIG)" ] && echo kubeconfig; } || { [ -n "$(site_cfg "$site" TOKEN)" ] && echo token; } || { [ -n "$(site_cfg "$site" USER)" ] && echo user/pass; } || echo "none(対話ログイン)")"
        if oc_site "$site" whoami &>/dev/null; then echo "login=OK($(oc_site "$site" whoami))"; else echo "login=NO"; fi
    done
    echo; say "リポジトリ構成 (相対パス依存)"
    for t in ../tekton-pipelines ../datamesh-dataproducts ../developerhub-skeleton ../datamesh-ai-agent-platform; do
        [ -d "$ROOT_DIR/$t" ] && echo "  ✓ $t" || { echo "  ✗ $t (clone が必要: ./droneshop.sh repos)"; miss=1; }
    done
    return $miss
}

cmd_stages() {
    echo "up:       $(stage_names "$PLAN_UP")"
    echo "down:     $(stage_names "$PLAN_DOWN")"
    echo "redeploy: apps=cicd / dataproducts=dataproducts / skupper=skupper-retoken / rhdh=rhdh-update"
}

# ----------------------------------------------------------------------------
# init: 対話で A/B/C/DH を登録して clusters.env を作る。
#   パスワードは保存しない。サイトごとの kubeconfig (.droneshop/kubeconfig-<SITE>) に
#   ログイン済みセッションだけを残し、clusters.env には API URL とパスだけを書く。
# ----------------------------------------------------------------------------
# AWS のキーを、AWS 標準の認証情報ファイル (~/.aws/credentials。AWS_SHARED_CREDENTIALS_FILE があればそれ) の、プロファイルに書く。
# キーは、引数には載せず、環境変数で python に渡す (ps に出ない)。ファイルは 0600。clusters.env には書かない
write_aws_profile() { # profile access_key secret_key
    AWS_P="$1" AWS_AK="$2" AWS_SK="$3" python3 - <<'PY'
import configparser, os
path = os.environ.get("AWS_SHARED_CREDENTIALS_FILE") or os.path.expanduser("~/.aws/credentials")
os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
cp = configparser.RawConfigParser()
cp.read(path)
p = os.environ["AWS_P"]
if not cp.has_section(p):
    cp.add_section(p)
cp.set(p, "aws_access_key_id", os.environ["AWS_AK"])
cp.set(p, "aws_secret_access_key", os.environ["AWS_SK"])
old = os.umask(0o077)
with open(path, "w") as f:
    cp.write(f)
os.umask(old)
os.chmod(path, 0o600)
PY
}

# init の続き: ディスク拡張用の AWS の認証情報と、GitHub の認証の確認 (どちらも任意)。
# AWS: サイトごとに Access Key ID と Secret Access Key を聞き、プロファイル droneshop-<サイト> に保存する (~/.aws/credentials)。
#      clusters.env に書くのは、目標サイズ (DISK_SIZE_GB) と、プロファイル名 (SITE_<X>_AWS_PROFILE) だけ。キーは書かないし、画面にも出さない。
#      Access Key ID が空のときは、既存のプロファイル名を聞く (それも空なら、そのサイトは飛ばす)。
# GitHub: 確認だけ。トークンは、聞かないし、保存しない。
# 結果は INIT_EXTRA (clusters.env に追記する行) に入れる
init_aws_github() {
    local sites="$1" size site def prof acct ak sk have_aws=0
    INIT_EXTRA=""
    echo
    echo "ノードのルートディスク (EBS) を up の disk ステージで広げる設定 (任意)。広げないときは、空 Enter。"
    def="${DISK_SIZE_GB:-}"
    read -rp "目標サイズ GiB${def:+ [$def]}: " size; size="${size:-$def}"
    case "$size" in
        '') ;;
        *[!0-9]*) warn "  整数ではないため、飛ばします"; size="" ;;
    esac
    if [ -n "$size" ]; then
        INIT_EXTRA="${INIT_EXTRA}DISK_SIZE_GB=${size}
"
        if command -v aws >/dev/null 2>&1; then have_aws=1
        else warn "  aws CLI が無いため、接続の確認はできません (キーとプロファイル名は保存します)"; fi
        for site in $sites; do
            def="$(site_cfg "$site" AWS_PROFILE)"
            echo "  [$site] AWS の認証情報 (キーは ~/.aws/credentials に保存。clusters.env には書きません)"
            read -rp "    Access Key ID (空 Enter: 既存のプロファイルを使う${def:+。今: $def}): " ak
            prof=""
            if [ -n "$ak" ]; then
                read -rsp "    Secret Access Key (非表示): " sk; echo
                if [ -z "$sk" ]; then warn "    Secret Access Key が空のため、$site は飛ばします"; continue; fi
                prof="droneshop-$(site_lower "$site")"
                if write_aws_profile "$prof" "$ak" "$sk"; then
                    ok "    $site: プロファイル $prof に保存しました"
                else
                    warn "    $site: 認証情報ファイルに書けませんでした。飛ばします"; sk=""; ak=""; continue
                fi
                sk=""; ak=""
            else
                read -rp "    既存の AWS プロファイル名${def:+ [$def]} (空 Enter で、このサイトは飛ばす): " prof; prof="${prof:-$def}"
                if [ -z "$prof" ]; then echo "    → $site のディスク拡張は飛ばします"; continue; fi
            fi
            if [ "$have_aws" = 1 ]; then
                if acct="$(aws sts get-caller-identity --profile "$prof" --query Account --output text 2>&1)"; then
                    ok "    $site: プロファイル $prof で AWS に接続できました (アカウント $acct)"
                else
                    warn "    $site: プロファイル $prof で AWS に接続できませんでした (名前は保存します): $(printf '%s' "$acct" | head -1)"
                fi
            fi
            INIT_EXTRA="${INIT_EXTRA}SITE_${site}_AWS_PROFILE=${prof}
"
        done
    fi
    echo
    echo "GitHub の認証 (確認だけ。トークンは、保存しません):"
    if [ -n "${GITHUB_TOKEN:-}" ]; then ok "  GITHUB_TOKEN: 環境変数にあります"
    elif command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then ok "  gh: ログイン済みです (up の中で、トークンを自動で取得します)"
    else warn "  GitHub の認証がありません。\`gh auth login\` を実行するか、GITHUB_TOKEN を環境に設定してください (無くても、deploy 中に聞かれます)"; fi
}

# secrets.env (.droneshop/secrets.env、権限 600) の KEY=値 を、置き換える。値は、画面にも引数にも出さない
secrets_env_set() { # key value
    local f="$STATE_DIR/secrets.env" t
    mkdir -p "$STATE_DIR"; t="$(umask 077; mktemp)"
    [ -f "$f" ] && grep -v "^$1=" "$f" > "$t"
    printf '%s=%s\n' "$1" "$2" >> "$t"
    ( umask 077; cat "$t" > "$f" ); command rm -f "$t"; chmod 600 "$f"
}

# init の続き: AI Agent の LLM の接続先。aiagent ステージには、接続先が必須 (無いと、deploy が失敗する)。
#   1) GPU を確保して、Qwen4 を動かす (up の gpu ステージ。ENABLE_GPU=1)  2) 外部の LLM API (URL・モデル・キー)  3) 後で決める
# キーは、.droneshop/secrets.env (権限 600) に保存し、clusters.env には書かない。結果は INIT_EXTRA / INIT_LLM_STRIP に入れる
init_llm() {
    local choice h url model key cur=3
    INIT_LLM_STRIP=""
    [ "${ENABLE_AIAGENT:-1}" = 1 ] || return 0
    [ "${ENABLE_GPU:-0}" = 1 ] && cur=1
    [ -n "${LLM_API_BASE_URL:-}" ] && cur=2
    echo
    echo "AI Agent の LLM の接続先 (aiagent ステージに必須):"
    echo "  1) GPU を確保して、Qwen4 を動かす (米国のクラスター → だめなら APAC の EC2。GPU の課金が始まる)"
    echo "  2) 外部の LLM API を使う (URL・モデル・キー)"
    echo "  3) 後で決める (今は、変えない)"
    read -rp "選択 [$cur]: " choice; choice="${choice:-$cur}"
    case "$choice" in
        1)
            INIT_LLM_STRIP='^(ENABLE_GPU|ENSURE_HOURS|LLM_API_BASE_URL|LLM_MODEL)='
            read -rp "  自動で終了するまでの時間 (APAC の EC2。課金を残さないため) [${ENSURE_HOURS:-4}]: " h; h="${h:-${ENSURE_HOURS:-4}}"
            case "$h" in ''|*[!0-9]*) warn "  整数ではないため、4 にします"; h=4 ;; esac
            INIT_EXTRA="${INIT_EXTRA}ENABLE_GPU=1
ENSURE_HOURS=${h}
"
            ok "  ENABLE_GPU=1 (自動終了 ${h} 時間)"
            if ! printf '%s' "$INIT_EXTRA" | grep -q '^SITE_DH_AWS_PROFILE=' && [ -z "$(site_cfg DH AWS_PROFILE)" ]; then
                warn "  DH の AWS プロファイルが無いため、APAC の EC2 は使えません (米国のクラスターだけ試します)。使うなら、init で DH の AWS キーを入れてください"
            fi ;;
        2)
            INIT_LLM_STRIP='^(ENABLE_GPU|ENSURE_HOURS|LLM_API_BASE_URL|LLM_MODEL)='
            read -rp "  LLM_API_BASE_URL (例: https://api.example.com/v1)${LLM_API_BASE_URL:+ [$LLM_API_BASE_URL]}: " url; url="${url:-${LLM_API_BASE_URL:-}}"
            [ -n "$url" ] || { warn "  URL が空のため、飛ばします"; INIT_LLM_STRIP=""; return 0; }
            read -rp "  LLM_MODEL [${LLM_MODEL:-deepseek-flash}]: " model; model="${model:-${LLM_MODEL:-deepseek-flash}}"
            read -rsp "  LLM_API_KEY (非表示。.droneshop/secrets.env に保存。空 Enter: 変えない): " key; echo
            INIT_EXTRA="${INIT_EXTRA}LLM_API_BASE_URL=${url}
LLM_MODEL=${model}
"
            if [ -n "$key" ]; then secrets_env_set LLM_API_KEY "$key" && ok "  LLM_API_KEY を $STATE_DIR/secrets.env に保存しました"; fi
            key="" ;;
        *) echo "  → 変えません" ;;
    esac
}

# init の続き: Keycloak (レルム ai-agent) のユーザーのパスワード。aiagent ステージの provision_keycloak が使う。
#   nmushino (初期ユーザー。Console の管理者 = レルムロール admin) と、user1〜user3 (利用者)。空 Enter: 変えない
# どちらも、一時パスワード (初回ログインで変更)。非表示で聞き、.droneshop/secrets.env (権限 600) に保存する。clusters.env には書かない
init_keycloak_users() {
    local p1="" p2=""
    [ "${ENABLE_AIAGENT:-1}" = 1 ] || return 0
    echo
    echo "Keycloak のユーザー (レルム ai-agent。どちらも、初回ログインで変更が必要な一時パスワード):"
    echo "  nmushino は、Console の管理者 (ロール admin) として、自動で作ります"
    read -rsp "  nmushino のパスワード (非表示。空 Enter: 変えない / 未設定なら、標準の値。docs/keycloak-users.md): " p1 || true; echo
    if [ -n "$p1" ]; then secrets_env_set KEYCLOAK_INITIAL_USER_PASSWORD "$p1" && ok "  nmushino のパスワードを $STATE_DIR/secrets.env に保存しました"; fi
    read -rsp "  user1〜user3 のパスワード (非表示。空 Enter: 変えない / 未設定なら、標準の値。docs/keycloak-users.md): " p2 || true; echo
    if [ -n "$p2" ]; then secrets_env_set KEYCLOAK_USER_PASSWORD "$p2" && ok "  user1〜user3 のパスワードを $STATE_DIR/secrets.env に保存しました"; fi
    p1=""; p2=""
}

# init: ログインした接続先が、記録 (.droneshop/expected-servers) と違うとき、新規 (作り直した) か既存かを聞く。
# 新規なら、そのサイトの記録だけを更新する (以降、up で止まらない)。既存 (N) なら、記録を変えない (ガードが止め続ける)
init_confirm_cluster() { # <site> <kubeconfig>
    local site="$1" kcf="$2" server exp ans=""
    server="$(KUBECONFIG="$kcf" oc whoami --show-server 2>/dev/null)" || return 0
    [ -n "$server" ] || return 0
    exp="$(CLUSTER_GUARD_DIR="${CLUSTER_GUARD_DIR:-$STATE_DIR}" cluster_guard_get "$kcf")"
    [ -n "$exp" ] && [ "${exp%/}" != "${server%/}" ] || return 0
    warn "  $site: 前回 (記録) と、別のクラスターです"
    echo "    記録済み: $exp"; echo "    いま    : $server"
    read -rp "    新しく作り直したクラスターですか (y: 記録を更新 / N: 記録を変えない) [y/N]: " ans
    case "$ans" in
        y|Y|yes|YES) CLUSTER_GUARD_DIR="${CLUSTER_GUARD_DIR:-$STATE_DIR}" cluster_guard_set "$kcf" "$server" && ok "    $site: 新しいクラスターとして記録しました" ;;
        *) warn "    記録は変えません。up の途中で、ガードが止まります (そのとき、画面で聞きます)" ;;
    esac
}

cmd_init() {
    local site label api choice kc user cur_server cfg_sites="" lines="" tmp
    mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
    cur_server="$(oc whoami --show-server 2>/dev/null || true)"

    echo "クラスタを登録します (A / B / C / DH と、あれば工場の F)。使わないサイトは API URL を空 Enter でスキップ。"
    [ -f "$CONFIG_FILE" ] && warn "既存の $CONFIG_FILE は clusters.env.bak に退避し、SITE_* 以外の設定は引き継ぎます。"
    echo

    for site in $ALL_SITES; do
        case "$site" in
            A) label="A  (web / counter)" ;; B) label="B  (qdca10 / qdca10pro / inventory)" ;;
            C) label="C  (homeoffice)" ;;   DH) label="DH (RHDH / OpenMetadata / AI Agent)" ;;
            F) label="F  (工場。無ければ空 Enter。模擬工場は B で動く)" ;;
        esac
        local def; def="$(site_cfg "$site" API)"
        read -rp "[$label] API URL${def:+ [$def]}: " api
        api="${api:-$def}"
        if [ -z "$api" ]; then echo "  → $site をスキップ"; continue; fi
        case "$api" in https://*) ;; *) api="https://$api" ;; esac
        case "$api" in *:[0-9]*) ;; *) api="${api%/}:6443" ;; esac

        kc="$STATE_DIR/kubeconfig-$site"
        echo "  認証方法: 1) ブラウザでログイン  2) ユーザー/パスワード  3) トークン  4) 現在ログイン中の ~/.kube/config を使う"
        read -rp "  選択 [1]: " choice; choice="${choice:-1}"
        if [ "$choice" = 1 ]; then
            ( umask 077; : > "$kc" )
            if ! login_web "$api" "$kc"; then
                warn "  $site: ブラウザでのログインに失敗しました (ブラウザが開けない、またはクラスターが非対応)。ユーザー/パスワードに切り替えます"
                choice=2
            fi
        fi
        case "$choice" in
            1) ;;      # ブラウザでログイン済み
            2)
                user="$OPT_USER"
                ( umask 077; : > "$kc" )
                echo "  ▶ ${user} のパスワードを入力してください (入力しても画面には表示されません)"
                KUBECONFIG="$kc" oc login "$api" -u "$user" --insecure-skip-tls-verify=true \
                    || { warn "  $site: ログイン失敗。スキップします"; continue; } ;;
            3)
                local tok; read -rsp "  トークン (非表示): " tok; echo
                ( umask 077; : > "$kc" )
                KUBECONFIG="$kc" oc login --server="$api" --token="$tok" --insecure-skip-tls-verify=true >/dev/null \
                    || { warn "  $site: ログイン失敗。スキップします"; continue; } ;;
            4)
                if [ "$cur_server" != "$api" ]; then
                    warn "  現在のログイン先 (${cur_server:-なし}) が入力した URL と一致しません。スキップします"; continue
                fi
                kc="${KUBECONFIG:-$HOME/.kube/config}" ;;
            *) warn "  不正な選択。スキップします"; continue ;;
        esac
        chmod 600 "$kc" 2>/dev/null || true
        ok "  $site: ログイン成功 ($(KUBECONFIG="$kc" oc whoami)@${api})"
        init_confirm_cluster "$site" "$kc"
        cfg_sites="$cfg_sites $site"
        lines="${lines}SITE_${site}_API=${api}
SITE_${site}_KUBECONFIG=${kc}
"
    done

    [ -n "$cfg_sites" ] || die "登録されたサイトがありません"
    init_aws_github "${cfg_sites# }"
    init_llm
    init_keycloak_users

    tmp="$(mktemp)"
    {
        echo "# droneshop.sh init で生成 ($(date '+%Y-%m-%d %H:%M'))。認証情報は含みません (kubeconfig のパスのみ)"
        echo "SITES=\"${cfg_sites# }\""
        printf '%s' "$lines"
        printf '%s' "$INIT_EXTRA"
        if [ -f "$CONFIG_FILE" ]; then
            echo
            grep -vE '^(SITES|DISK_SIZE_GB|SITE_[A-Z]+_(API|TOKEN|USER|PASSWORD|KUBECONFIG|AWS_PROFILE))=' "$CONFIG_FILE" | grep -vE '^# droneshop.sh init' | grep -vE "${INIT_LLM_STRIP:-^\$}" || true
        fi
    } > "$tmp"
    if [ -f "$CONFIG_FILE" ]; then cp -p "$CONFIG_FILE" "$CONFIG_FILE.bak"; fi
    ( umask 077; cat "$tmp" > "$CONFIG_FILE" ); rm -f "$tmp"
    chmod 600 "$CONFIG_FILE"
    echo; ok "$CONFIG_FILE を作成しました (サイト:${cfg_sites})"
    echo
    repo_clone_missing || warn "リポジトリの準備に失敗がありました。クラスタの登録は完了しています"
    echo "次: ./droneshop.sh doctor  →  ./droneshop.sh up --dry-run"
}

# ----------------------------------------------------------------------------
# ディスパッチ
# ----------------------------------------------------------------------------
if [ -n "$OPT_SITES" ]; then
    for s in $OPT_SITES; do valid_site "$s" || die "不正なサイト名: $s (A,B,C,DH)"; done
fi

confirm_down() {
    if [ "$YES" = 1 ] || [ "$DRY_RUN" = 1 ]; then return 0; fi
    local site
    warn "以下のクラスタのリソースを削除します:"
    for site in $(selected_sites); do warn "  $site  $(site_cfg "$site" API)"; done
    local ans
    read -rp "本当に実行しますか？ (yes/no): " ans
    [ "$ans" = yes ] || die "中断しました"
}

# login ステージを除外しても kubeconfig が無いと失敗するため、実行系コマンドは常に先にログイン確認する
ensure_logins() {
    local site
    [ "$DRY_RUN" = 1 ] && return 0
    for site in $(selected_sites); do
        # single は、接続先の一致まで site_login が確かめる (B・C・DH に、前のクラスタの接続情報が残っていることがある)
        if [ "$TOPOLOGY" = single ] || ! oc_site "$site" whoami &>/dev/null; then site_login "$site" || die "$site にログインできません"; fi
    done
}

case "$CMD" in help|-h|--help|""|keychain|init|history|stages|publish-apps) ;; *) share_single_login || die "A の接続情報を B・C・DH に写せません" ;; esac

case "$CMD" in
    up)
        say "droneshop up  sites=[$(selected_sites)]$([ "$DRY_RUN" = 1 ] && echo ' (dry-run)')"
        _skip=""; for _s in $ALL_SITES; do in_list "$_s" "$SITES" && [ -z "$(site_cfg "$_s" API)" ] && _skip="$_skip $_s"; done
        [ -n "$_skip" ] && any_site_api && say "  (API が未設定のため、対象外:${_skip})"
        ensure_logins
        # ボリュームを使う platform を動かすときだけ、先に接続枠を確かめる
        if [ "$DRY_RUN" != 1 ] && [ -z "${DRONESHOP_TEST_PLAN:-}" ] && { [ -z "$OPT_ONLY" ] || in_list platform "$OPT_ONLY"; } && ! in_list platform "$OPT_SKIP"; then
            _first="$(selected_sites)"; check_volume_slots "${_first%% *}" || exit 1
        fi
        run_plan "$PLAN_UP" ;;
    down)
        confirm_down; ensure_logins
        CMD=down; run_plan "$PLAN_DOWN" ;;
    publish-apps) cmd_publish_apps ;;
    update-apps)
        OPT_SITES=DH   # 3 つのアプリは DH にあるので、ログインは DH だけ (1 クラスタ構成は、A の接続情報を使う)
        ensure_logins
        export YATA_REQUIRED=1   # 更新では、Yata の失敗も失敗にする
        run_plan "$PLAN_UPDATE_APPS" ;;
    stop)    ensure_logins; run_plan "$PLAN_STOP" ;;
    start)   ensure_logins; run_plan "$PLAN_START" ;;
    redeploy)
        ensure_logins
        case "${POSITIONAL:-apps}" in
            apps)         run_plan "config:A,B,C gitops-setup:A,B,C cicd:A,B,C cicd-web:A" ;;
            dataproducts) run_plan "dataproducts:A,B,C" ;;
            skupper)      run_plan "skupper-retoken:A,B,C,DH" ;;
            rhdh)         run_plan "rhdh-update:DH" ;;
            all)          run_plan "skupper-retoken:A,B,C,DH config:A,B,C gitops-setup:A,B,C cicd:A,B,C cicd-web:A dataproducts:A,B,C rhdh-update:DH" ;;
            *) die "redeploy の対象は apps|dataproducts|skupper|rhdh|all です" ;;
        esac ;;
    status)  ensure_logins; cmd_status ;;
    verify)  ensure_logins; cmd_verify ;;
    overview)  cmd_overview ;;
    preflight) cmd_preflight ;;
    history)
        set -- $POSITIONAL
        sub="${1:-list}"; [ $# -gt 0 ] && shift
        RR=(python3 -I "$SCRIPTS/lib/run-record.py")
        case "$sub" in
            list)    say "実行の記録 (新しい順)"; "${RR[@]}" list "$STATE_DIR" "${1:-10}" ;;
            show)    [ -n "${1:-}" ] || die "使い方: ./droneshop.sh history show <id>"; "${RR[@]}" show "$STATE_DIR" "$1" ;;
            compare) "${RR[@]}" compare "$STATE_DIR" "$@" ;;
            delete)  [ $# -gt 0 ] || die "使い方: ./droneshop.sh history delete <id>..."; "${RR[@]}" delete "$STATE_DIR" "$@" ;;
            prune)   [ -n "${1:-}" ] || die "使い方: ./droneshop.sh history prune <残す件数>"; "${RR[@]}" prune "$STATE_DIR" "$1" ;;
            clear)   if [ "$YES" != 1 ]; then printf '実行の記録とログを、すべて削除します。続けるには clear と入力: '; read -r a </dev/tty || a=""; [ "$a" = clear ] || die "中止しました"; fi
                     "${RR[@]}" clear "$STATE_DIR" ;;
            *)       die "使い方: ./droneshop.sh history [list [N]|show <id>|compare [<id> <id>]|delete <id>...|prune <N>|clear [--yes]]" ;;
        esac ;;
    keychain)
        set -- $POSITIONAL
        sub="${1:-}"; name="${2:-}"
        case "$sub" in
            set)    [ -n "$name" ] || die "使い方: ./droneshop.sh keychain set <名前>"; kc_set "$name" && ok "登録しました: $name (clusters.env には keychain:$name と書きます)" ;;
            check)  [ -n "$name" ] || die "使い方: ./droneshop.sh keychain check <名前>"
                    if v="$(kc_get "$name")" && [ -n "$v" ]; then ok "$name: あります (${#v} 文字。値は表示しません)"; else err "$name: ありません"; exit 1; fi ;;
            delete) [ -n "$name" ] || die "使い方: ./droneshop.sh keychain delete <名前>"; kc_del "$name" && ok "削除しました: $name" || { err "$name: ありません"; exit 1; } ;;
            list)   # 設定ファイルで、keychain: と書いた名前が、登録済みか
                    n=0; for var in $(compgen -v); do val="${!var-}"; case "$val" in keychain:?*) n=$((n+1)); nm="${val#keychain:}"; if kc_has "$nm"; then ok "  ✓ $var → $nm"; else err "  ✗ $var → $nm (未登録)"; fi ;; esac; done
                    [ "$n" -gt 0 ] || say "  設定ファイルに keychain:<名前> はありません" ;;
            *)      die "使い方: ./droneshop.sh keychain set|check|delete <名前> / list" ;;
        esac ;;
    login)
        for s in $(selected_sites); do site_login "$s" || exit 1; done ;;
    init)    cmd_init ;;
    repos)   repo_clone_missing ;;
    secrets) case "${POSITIONAL:-check}" in check|apply) run_secrets "${POSITIONAL:-check}" ;; *) die "secrets の対象は check|apply です" ;; esac ;;
    doctor)  cmd_doctor ;;
    stages)  cmd_stages ;;
    ""|-h|--help|help) usage ;;
    *) die "不明なコマンド: $CMD (./droneshop.sh --help)" ;;
esac
