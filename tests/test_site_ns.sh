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
ns() { TOPOLOGY="$1" bash -c '. "$1/script/lib/demo-ns.sh"; demo_ns_of "$2"' _ "$ROOT" "$2"; }
check "multi の A は既定" test "$(ns multi A)" = quarkusdroneshop-demo
check "single の A は -a" test "$(ns single A)" = quarkusdroneshop-demo-a
check "single の C は -c" test "$(ns single C)" = quarkusdroneshop-demo-c
check "single の DH は既定" test "$(ns single DH)" = quarkusdroneshop-demo

run() { DRONESHOP_STATE_DIR="$W/state" CLUSTER_GUARD_DIR="$W/guard" "$ROOT/droneshop.sh" "$@" --config "$W/clusters.env" 2>&1; }
# 接続先の置き換え
printf 'b: external-shop-cluster-kafka-bsite:9094\np: external-shop-cluster-postgres-asite\n' > "$W/b.yaml"
out="$(DEMO_NS=quarkusdroneshop-demo-a TMPDIR="$W" bash -c '. "$1/script/lib/demo-ns.sh"; ns_file "$2"' _ "$ROOT" "$W/b.yaml")"
check "Kafka はクラスタ内の Service" grep -qx 'b: shop-cluster-kafka-bootstrap.quarkusdroneshop-demo-b.svc:9092' "$out"
check "PostgreSQL はクラスタ内の Service" grep -qx 'p: droneshopdb-ha.quarkusdroneshop-demo-a.svc' "$out"

# 実行計画 (dry-run)
printf 'TOPOLOGY=single\nPARALLEL=1\nSITE_A_API=https://api.one:6443\nSITE_B_API=https://api.one:6443\nSITE_C_API=https://api.one:6443\n' > "$W/clusters.env"
o="$(run up -n --site A,B,C)"; rc=$?
check "single の up の dry-run" test "$rc" = 0
check "Skupper は使わない" bash -c '! grep -q "skupper deploy" <<<"$1"' _ "$o"
check "MirrorMaker2 は site-link" grep -q '(B) env SKUPPER_SITE=B .*ocpdeploy.sh site-link' <<<"$o"
check "負荷テストツールは実行する" bash -c '! grep -q "gangi は飛ばします" <<<"$1"' _ "$o"
dh="$(run up -n --site DH)"
check "AI Agent・GitOps・Gateway も実行する" bash -c '! grep -qE "(aiagent|gitops|gateway|gangi) は飛ばします" <<<"$1"' _ "$dh"
check "Console は実行する" bash -c '! grep -q "console は飛ばします" <<<"$1"' _ "$o"
check "データプロダクトは実行する" bash -c '! grep -q "dataproducts は飛ばします" <<<"$1"' _ "$o"
check "CI/CD は実行する" bash -c '! grep -q "cicd は飛ばします" <<<"$1"' _ "$o"

# アプリの Pipeline と Application の書き換え
render() { python3 "$ROOT/script/lib/render-app-ns.py" "$1"; }
P='REPO=image-registry.openshift-image-registry.svc:5000/$NS/counter
NS=quarkusdroneshop-demo
  - name: $REPO
    newName: $REPO
ns: quarkusdroneshop-demo-edge'
r="$(render quarkusdroneshop-demo-a <<<"$P")"
check "Pipeline の Namespace を置き換える" grep -qx 'NS=quarkusdroneshop-demo-a' <<<"$r"
check "images の元の名前は残す" grep -qx '  - name: image-registry.openshift-image-registry.svc:5000/quarkusdroneshop-demo/counter' <<<"$r"
check "別の名前は置き換えない" grep -qx 'ns: quarkusdroneshop-demo-edge' <<<"$r"
A='kind: Application
metadata:
  name: quarkusdroneshop-counter
spec:
  source:
    path: deploy/base
  destination:
    namespace: quarkusdroneshop-demo'
r="$(render quarkusdroneshop-demo-a <<<"$A")"
check "Application のイメージをサイトの Namespace にする" grep -qF -- '/quarkusdroneshop-demo/counter=image-registry.openshift-image-registry.svc:5000/quarkusdroneshop-demo-a/counter:latest' <<<"$r"
check "既定の Namespace なら変えない" test "$(render quarkusdroneshop-demo <<<"$A")" = "$A"
o="$(run down -n --site A --yes)"
check "撤去で CI の Namespace は消さない" bash -c '! grep -q "pipeline cleanup" <<<"$1"' _ "$o"
printf 'TOPOLOGY=single\nSITE_A_API=https://api.one:6443\nSITE_B_API=https://api.old:6443\nSITE_DH_API=https://api.olddh:6443\nSITE_DH_KUBECONFIG=/nonexistent/config\n' > "$W/clusters.env"
o="$(run up -n --only login)"; rc=$?
check "A の設定だけで dry-run できる" test "$rc" = 0
check "B・DH の前の接続先は使わない" bash -c '! grep -q "api.old" <<<"$1"' _ "$o"
check "ログインは A の接続情報を使う" grep -q '(DH) A の接続情報を使う' <<<"$o"
check "clusters.env は変えない" grep -qx 'SITE_B_API=https://api.old:6443' "$W/clusters.env"
printf 'TOPOLOGY=single\nSITE_B_API=https://api.one:6443\n' > "$W/clusters.env"
o="$(run up -n --site A)"; rc=$?
check "SITE_A_API が無ければ止める" test "$rc" != 0

# A の接続情報を B・C・DH に写す (偽の oc)
mkdir -p "$W/bin" "$W/state"
cat > "$W/bin/oc" <<'OC'
#!/bin/sh
case "$*" in *--show-server*) cat "$KUBECONFIG" ;; *whoami*) echo admin ;; esac
OC
chmod +x "$W/bin/oc"
echo 'https://api.one:6443' > "$W/state/kubeconfig-A"; echo 'https://api.old:6443' > "$W/state/kubeconfig-DH"
printf 'TOPOLOGY=single\nSITE_A_API=https://api.one:6443\n' > "$W/clusters.env"
PATH="$W/bin:$PATH" run stages >/dev/null
for s in B C DH; do check "$s に A の接続情報を写す" cmp -s "$W/state/kubeconfig-A" "$W/state/kubeconfig-$s"; done
echo 'https://api.other:6443' > "$W/state/kubeconfig-A"
PATH="$W/bin:$PATH" run stages >/dev/null
check "A が違う接続先なら写さない" grep -qx 'https://api.one:6443' "$W/state/kubeconfig-B"
# Console の接続先は、single ではサイトの Namespace ごとに集める (偽の oc)
mkdir -p "$W/con"
cat > "$W/con/oc" <<'OC'
#!/bin/sh
ns=""; prev=""; for a in "$@"; do [ "$prev" = -n ] && ns="$a"; prev="$a"; done
case "$*" in
    "get route -n "*dataproducts-flink-console*) echo "flink-$ns.apps.example" ;;
    *) exit 1 ;;
esac
OC
chmod +x "$W/con/oc"
{ echo 'set -euo pipefail'; echo "source '$ROOT/script/lib/demo-ns.sh'"
  sed -n '/^_site_get()/,/^_ensure_routes()/p' "$ROOT/script/datamesh-console.sh" | sed '$d' | grep -v '^#'
  sed -n '/^discover_live_env()/,/^    if \[ -z "\$flink" \]/p' "$ROOT/script/datamesh-console.sh" | sed '$d'
  echo '    echo "FLINK=$flink BOOT=${SITE_B_BOOTSTRAP:-}"'; echo '}'; echo 'DATAMESH_CREATE_ROUTES=0; discover_live_env x'
} > "$W/con/run.sh"
: > "$W/con/kc"
r="$(PATH="$W/con:$PATH" TOPOLOGY=single SITE_KUBECONFIG_A="$W/con/kc" SITE_KUBECONFIG_B="$W/con/kc" SITE_KUBECONFIG_C="$W/con/kc" bash "$W/con/run.sh" 2>&1)"
check "Flink の接続先がサイトごとに分かれる" grep -qF 'FLINK=https://flink-quarkusdroneshop-demo-a.apps.example,https://flink-quarkusdroneshop-demo-b.apps.example,https://flink-quarkusdroneshop-demo-c.apps.example' <<<"$r"
check "Kafka はクラスタ内の Service を使う" grep -qF 'BOOT=shop-cluster-kafka-bootstrap.quarkusdroneshop-demo-b.svc:9092' <<<"$r"

echo 'TOPOLOGY=bogus' > "$W/clusters.env"
o="$(run stages)"; rc=$?
check "不明な TOPOLOGY は止める" test "$rc" != 0

# 削除で Operator を消さない
check "cleanup は Operator を消さない" bash -c '! grep -qE "oc delete (operator|csv|subscription) .*openshift-operators" "$1/script/ocpdeploy.sh"' _ "$ROOT"
exit $NG
