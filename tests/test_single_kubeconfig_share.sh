#!/usr/bin/env bash
# 1 クラスタ構成で A の kubeconfig を B・C・DH に写す処理 (share_single_login) を、手元の kubeconfig だけで試す。
# クラスターには接続しない (oc whoami --show-server は、kubeconfig を読むだけ)。
#   使い方: ./tests/test_single_kubeconfig_share.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
eval "$(sed -n '/^kc_identity() {/p;/^kc_server() {/p;/^share_single_login() {/,/^}/p' "$ROOT/droneshop.sh")"
TOPOLOGY=single; DRY_RUN=0; API=https://api.ex.test:6443
site_kc() { echo "$W/kubeconfig-$1"; }; site_cfg() { echo "$API"; }; cluster_guard_set() { echo "$(basename "$1") $2" >> "$W/guard"; }
make() { # file token namespace
    printf 'apiVersion: v1\nkind: Config\ncurrent-context: c\nclusters:\n- name: k\n  cluster: {server: %s}\nusers:\n- name: u\n  user: {token: %s}\ncontexts:\n- name: c\n  context: {cluster: k, user: u, namespace: %s}\n' "${4:-$API}" "$2" "$3" > "$W/$1"; }
ns() { KUBECONFIG="$W/$1" oc config view --minify -o 'jsonpath={..namespace}'; }
tok() { KUBECONFIG="$W/$1" oc config view --raw --minify -o 'jsonpath={.users[0].user.token}'; }
make kubeconfig-A t1 demo-a; make kubeconfig-DH t1 rhdh
share_single_login
check "無いファイルは作る" test -s "$W/kubeconfig-B"
check "認証が同じなら、Namespace を変えない" test "$(ns kubeconfig-DH)" = rhdh
make kubeconfig-A t2 demo-a; share_single_login
check "ログインし直したら、新しい認証を写す" test "$(tok kubeconfig-DH)" = t2
check "写しても、Namespace は保つ" test "$(ns kubeconfig-DH)" = rhdh
make kubeconfig-DH old ai-agent-platform https://api.old.test:6443; share_single_login
check "クラスタを作り直したら、認証を写す" test "$(tok kubeconfig-DH)" = t2
check "作り直す前の Namespace は、引き継がない" test "$(ns kubeconfig-DH)" = demo-a
check "A の記録も、いまの接続先にする" grep -qx "kubeconfig-A $API" "$W/guard"
command rm -f "$W/guard"; make kubeconfig-A t3 demo-a https://api.other.test:6443; share_single_login
check "設定と違う接続先なら、記録を変えない" test ! -e "$W/guard"
check "stages では写さない" grep -q 'history|stages|publish-apps) ;;' "$ROOT/droneshop.sh"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
