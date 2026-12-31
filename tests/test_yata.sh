#!/usr/bin/env bash
# yata.sh: イメージのタグの選び方、Secret の扱い、チャートの展開を、偽の oc で試す。クラスタには接続しない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/script/yata.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
fn() { sed -n "/^$1() {/,/^}/p" "$S"; }
eval "$(fn image_tag)"; eval "$(fn ensure_secret)"
RED=; RESET=; IMAGE=quay.io/x/yata; NS=yata
newest_tag() { echo abc1234; }

image_exists() { [ "$1" = latest ]; }
check "latest があれば使う" test "$(image_tag)" = latest
image_exists() { [ "$1" = abc1234 ]; }
check "latest が無ければ、最後に公開されたタグ" test "$(image_tag)" = abc1234
image_exists() { return 1; }
image_tag >/dev/null 2>&1; check "取得できなければ、失敗する" test $? != 0

oc() { case "$*" in
    "get secret"*) printf 'b2xkcGFzcw==' ;;
    "create secret"*) cat > "$T/env"; echo x ;;
    *) cat >/dev/null ;; esac; }
ensure_secret client1
check "データベースのパスワードは、前の値を使う" grep -qx 'YATA_DB_PASSWORD=oldpass' "$T/env"
oc() { case "$*" in "get secret"*) return 1 ;; "create secret"*) cat > "$T/env"; echo x ;; *) cat >/dev/null ;; esac; }
ensure_secret client1
check "無ければ作る" grep -qE '^YATA_DB_PASSWORD=[0-9a-f]{48}$' "$T/env"

CHART="$ROOT/../datamesh-yatasecurityinsight/deploy/helm/yata"
if command -v helm >/dev/null && [ -f "$CHART/templates/postgres.yaml" ]; then
    o="$(helm template yata "$CHART" --set-string image.repository=r --set-string image.tag=t \
        --set-string publicUrl=https://y.example --set-string oidc.issuer=https://k/realms/rhdh \
        --set-string existingSecret=yata-secrets --set postgres.enabled=true)"
    check "チャートが展開でき、Route と Postgres がある" test "$(grep -cE '^kind: (Route|PersistentVolumeClaim)$' <<<"$o")" = 2
    check "本体は、同じ namespace の Postgres につなぐ" grep -q 'jdbc:postgresql://yata-postgres:5432/yata' <<<"$o"
else
    echo "  SKIP チャートの確認 (helm かチャートがありません)"
fi
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
