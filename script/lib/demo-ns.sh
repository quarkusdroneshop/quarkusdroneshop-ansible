# shellcheck shell=bash
# アプリの Namespace。droneshop.sh が、サイトごとに DEMO_NS を渡す (1 クラスタ構成の準備。docs は documentation の single-cluster-design.md)。
# 単体で実行したときや、複数クラスタ構成では、quarkusdroneshop-demo のまま。
DEMO_NS_DEFAULT="quarkusdroneshop-demo"
DEMO_NS="${DEMO_NS:-$DEMO_NS_DEFAULT}"

# ns_file <ファイル>: 適用するファイルのパスを出す。Namespace が既定なら、元のファイルのまま。
# 違うときは、Namespace を置き換えた写しを作る (quarkusdroneshop-demo-edge のような別の名前は、置き換えない)
ns_file() {
    if [ "$DEMO_NS" = "$DEMO_NS_DEFAULT" ]; then printf '%s\n' "$1"; return 0; fi
    local dir="${TMPDIR:-/tmp}/droneshop-ns-$(id -u)/$DEMO_NS" out
    (umask 077; mkdir -p "$dir") || return 1
    out="$dir/$(basename "$1")"
    sed -E "s/${DEMO_NS_DEFAULT}([^-a-z0-9]|\$)/${DEMO_NS}\\1/g" "$1" > "$out" || return 1
    printf '%s\n' "$out"
}
