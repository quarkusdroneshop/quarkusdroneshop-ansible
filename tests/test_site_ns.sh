#!/usr/bin/env bash
# サイトごとの Namespace (TOPOLOGY) の試験。クラスタには接続しない
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
NG=0
check() { local n="$1"; shift; if "$@"; then echo "OK: $n"; else echo "NG: $n"; NG=1; fi; }

# ns_file: 既定なら元のパス、違うときは置き換えた写し
printf 'namespace: quarkusdroneshop-demo\nhost: shop.quarkusdroneshop-demo.svc\nrepo: quarkusdroneshop-demo-edge\n' > "$W/a.yaml"
def="$(env -u DEMO_NS bash -c '. "$1/script/lib/demo-ns.sh"; ns_file "$2"' _ "$ROOT" "$W/a.yaml")"
check "既定は元のファイル" test "$def" = "$W/a.yaml"
out="$(DEMO_NS=quarkusdroneshop-demo-b TMPDIR="$W" bash -c '. "$1/script/lib/demo-ns.sh"; ns_file "$2"' _ "$ROOT" "$W/a.yaml")"
check "namespace を置き換える" grep -qx 'namespace: quarkusdroneshop-demo-b' "$out"
check "Service の名前を置き換える" grep -qx 'host: shop.quarkusdroneshop-demo-b.svc' "$out"
check "別の名前は置き換えない" grep -qx 'repo: quarkusdroneshop-demo-edge' "$out"
check "元のファイルは変えない" grep -qx 'namespace: quarkusdroneshop-demo' "$W/a.yaml"

# droneshop.sh の site_ns
: > "$W/clusters.env"
fn="$(sed -n '/^site_ns() {/,/^}/p' "$ROOT/droneshop.sh")"
ns() { bash -c "TOPOLOGY=$1; DEMO_NS_DEFAULT=quarkusdroneshop-demo; $fn; site_ns $2"; }
check "multi の A は既定" test "$(ns multi A)" = quarkusdroneshop-demo
check "single の A は -a" test "$(ns single A)" = quarkusdroneshop-demo-a
check "single の C は -c" test "$(ns single C)" = quarkusdroneshop-demo-c
check "single の DH は既定" test "$(ns single DH)" = quarkusdroneshop-demo

run() { DRONESHOP_STATE_DIR="$W/state" CLUSTER_GUARD_DIR="$W/guard" "$ROOT/droneshop.sh" "$@" --config "$W/clusters.env" 2>&1; }
echo 'TOPOLOGY=single' > "$W/clusters.env"
o="$(run up --site A)"; rc=$?
check "single の up は止める" test "$rc" != 0
check "理由を表示する" grep -q 'まだ実行できません' <<<"$o"
o="$(run down --site A --yes)"; rc=$?
check "single の down は止める" test "$rc" != 0
echo 'TOPOLOGY=bogus' > "$W/clusters.env"
o="$(run stages)"; rc=$?
check "不明な TOPOLOGY は止める" test "$rc" != 0

# 削除で Operator を消さない
check "cleanup は Operator を消さない" bash -c '! grep -qE "oc delete (operator|csv|subscription) .*openshift-operators" "$1/script/ocpdeploy.sh"' _ "$ROOT"
exit $NG
