#!/usr/bin/env bash
# ocpdeploy.sh の detect_dataproducts_site (クラスターのドメイン → asite/bsite/csite) を、関数だけ取り出して試す。
#   使い方: ./tests/test_site_detect.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^detect_dataproducts_site() {/,/^}/p' "$ROOT/script/ocpdeploy.sh" > "$W/fn.sh"
cat > "$W/clusters.env" <<'ENV'
SITE_A_API=https://api.ocp.aaaaa.sandbox111.opentlc.com:6443
SITE_B_API="https://api.ocp.bbbbb.sandbox222.opentlc.com:6443"
SITE_C_API=https://api.ocp.ccccc.sandbox333.opentlc.com:6443
ENV
run() { # DOMAIN_NAME [SITE_DOMAIN_B]
    ( REPO_ROOT="$W"; DOMAIN_NAME="$1"; [ -n "$2" ] && SITE_DOMAIN_B="$2"; . "$W/fn.sh"; detect_dataproducts_site ) 2>/dev/null
}
check "A: clusters.env の SITE_A_API と一致" test "$(run ocp.aaaaa.sandbox111.opentlc.com)" = asite
check "B: 引用符つきの値でも一致" test "$(run ocp.bbbbb.sandbox222.opentlc.com)" = bsite
check "C: 一致" test "$(run ocp.ccccc.sandbox333.opentlc.com)" = csite
check "どれにも一致しなければ失敗する" bash -c "! ( REPO_ROOT='$W'; DOMAIN_NAME=ocp.zzzzz.sandbox9.opentlc.com; . '$W/fn.sh'; detect_dataproducts_site ) >/dev/null 2>&1"
check "SITE_DOMAIN_B (droneshop.sh が渡す) を先に使う" test "$(run ocp.new.sandbox444.opentlc.com apps.ocp.new.sandbox444.opentlc.com)" = bsite
check "旧クラスターのドメインを、コードに固定していない" bash -c "! grep -qE 'zgjl6|659hh|2cqhd|44gnd' '$ROOT/script/ocpdeploy.sh'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
