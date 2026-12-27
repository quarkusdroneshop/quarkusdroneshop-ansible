#!/usr/bin/env bash
# droneshop.sh の factory-enable ステージ
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; W=$(mktemp -d); ok=0; ng=0
check() { if "${@:2}"; then echo "  OK   $1"; ok=$((ok+1)); else echo "  NG   $1"; ng=$((ng+1)); fi; }
fn="$(sed -n '/^factory_enable() {/,/^}/p' "$ROOT/droneshop.sh")"
# $1=サイト $2=有効化済みのキー $3=無い Deployment
run() {
  ( DRY_RUN=0; DEMO_NS=ns; SCRIPTS=S; HAVE="$2"; MISSING="$3"
    site_kc() { echo "kc-$1"; }; warn() { echo "WARN $*"; }; in_site() { shift; echo "RUN $*"; }
    oc() { case "$*" in
        *"get configmap"*) for k in $HAVE; do [[ "$*" == *"$k"* && "$KUBECONFIG" == "kc-${k%%:*}" ]] && echo true; [[ "${k#*:}" != "$k" && "$*" == *".${k#*:}}"* && "$KUBECONFIG" == "kc-${k%%:*}" ]] && echo true; done; return 0 ;;
        *"get deployment $MISSING "*) return 1 ;; esac; }
    eval "$fn"; factory_enable "$1" )
}
o="$(run B "" none)"; check "B: 未有効なら enable を実行" grep -q "RUN S/factory-demo.sh enable --site B --apply" <<<"$o"
o="$(run B "B:DRONESHOP_FACADE_ENABLED" none)"; check "B: 有効化済みなら何もしない" bash -c '! grep -q RUN <<<"$1"' _ "$o"
o="$(run B "" qdca10)"; check "B: 未配備なら飛ばす" bash -c 'grep -q WARN <<<"$1" && ! grep -q RUN <<<"$1"' _ "$o"
o="$(run A "" none)"; check "A: B が無効なら飛ばす" bash -c 'grep -q WARN <<<"$1" && ! grep -q RUN <<<"$1"' _ "$o"
o="$(run A "B:DRONESHOP_FACADE_ENABLED" none)"; check "A: B が有効なら enable を実行" grep -q "RUN S/factory-demo.sh enable --site A --apply" <<<"$o"
check "up の計画は automation の後に B、A" grep -q 'automation:A,B,C,DH factory-enable:B,A gitops:DH' "$ROOT/droneshop.sh"
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
