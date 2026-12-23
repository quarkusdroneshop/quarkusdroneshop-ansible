#!/usr/bin/env bash
# site_kc: clusters.env のホストの絶対パスが、コンテナの中に無いとき、STATE_DIR の同名のファイルを使う
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/state" "$W/other"; : > "$W/state/kubeconfig-A"; : > "$W/other/kubeconfig-B"; : > "$W/other/config"
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox2.opentlc.com:6443\nSITE_A_KUBECONFIG=/Users/nobody/x/.droneshop/kubeconfig-A\nSITE_B_KUBECONFIG=%s/other/kubeconfig-B\n' "$W" > "$W/c.env"
out="$(DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" up --only disk --dry-run --config "$W/c.env" 2>&1)"
check "ホストの絶対パスが無ければ、STATE_DIR の同名のファイルを使う (エラーにならない)" bash -c "! grep -q '見つかりません\|no such file' <<<'$out'"
check "出力に、存在しないホストのパスを使った形跡が無い" bash -c "! grep -q '/Users/nobody' <<<'$out' || ! grep -q 'KUBECONFIG=/Users/nobody' <<<'$out'"
sed -n '/^site_kc()/,/^}/p' "$ROOT/droneshop.sh" > "$W/fn.sh"
kc() { # サイト 設定値(空なら未設定)  → site_kc の結果
    ( STATE_DIR="$W/state"; [ -n "$2" ] && export "SITE_${1}_KUBECONFIG=$2"; . "$W/fn.sh"; site_kc "$1" )
}
check "site_kc は、ホストのパスが無ければ、STATE_DIR のパスを返す" [ "$(kc A /Users/nobody/x/.droneshop/kubeconfig-A)" = "$W/state/kubeconfig-A" ]
check "あるパスは、そのまま使う" [ "$(kc B "$W/other/kubeconfig-B")" = "$W/other/kubeconfig-B" ]
check "別名 (config) の指定は、無くても、変えない" [ "$(kc A /nowhere/config)" = /nowhere/config ]
check "未指定は、STATE_DIR のパス" [ "$(kc A '')" = "$W/state/kubeconfig-A" ]
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
