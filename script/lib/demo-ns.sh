# shellcheck shell=bash
# アプリの Namespace。droneshop.sh が、サイトごとに DEMO_NS を渡す (1 クラスタ構成の準備。docs は documentation の single-cluster-design.md)。
# 単体で実行したときや、複数クラスタ構成では、quarkusdroneshop-demo のまま。
DEMO_NS_DEFAULT="quarkusdroneshop-demo"
DEMO_NS="${DEMO_NS:-$DEMO_NS_DEFAULT}"

# demo_ns_of <サイト>: そのサイトのアプリの Namespace。TOPOLOGY=single の A・B・C だけ、末尾に -a・-b・-c が付く
demo_ns_of() {
    if [ "${TOPOLOGY:-multi}" = single ]; then
        case "$1" in A|B|C) echo "$DEMO_NS_DEFAULT-$(echo "$1" | tr '[:upper:]' '[:lower:]')"; return 0 ;; esac
    fi
    echo "$DEMO_NS_DEFAULT"
}

# ns_file <ファイル>: 適用するファイルのパスを出す。Namespace が既定なら、元のファイルのまま。
# 違うとき (1 クラスタ構成) は、Namespace と、Skupper 経由の接続先をクラスタ内の Service に置き換えた写しを作る (quarkusdroneshop-demo-edge のような別の名前は、置き換えない)
ns_file() {
    if [ "$DEMO_NS" = "$DEMO_NS_DEFAULT" ]; then printf '%s\n' "$1"; return 0; fi
    local dir="${TMPDIR:-/tmp}/droneshop-ns-$(id -u)/$DEMO_NS" out
    (umask 077; mkdir -p "$dir") || return 1
    out="$dir/$(basename "$1")"
    local expr=(-e "s/${DEMO_NS_DEFAULT}([^-a-z0-9]|\$)/${DEMO_NS}\\1/g") s ns
    for s in a b c; do
        ns="$DEMO_NS_DEFAULT-$s"
        expr+=(-e "s/external-shop-cluster-kafka-${s}site:9094/shop-cluster-kafka-bootstrap.${ns}.svc:9092/g")
        expr+=(-e "s/external-shop-cluster-postgres-${s}site/droneshopdb-ha.${ns}.svc/g")
    done
    sed -E "${expr[@]}" "$1" > "$out" || return 1
    printf '%s\n' "$out"
}

# render_app_ns: アプリの Pipeline・Application (stdin) を、DEMO_NS 向けに書き換える (stdout)。既定の Namespace なら、そのまま
render_app_ns() {
    if [ "$DEMO_NS" = "$DEMO_NS_DEFAULT" ]; then cat; return; fi
    python3 "$(dirname "${BASH_SOURCE[0]}")/render-app-ns.py" "$DEMO_NS"
}
