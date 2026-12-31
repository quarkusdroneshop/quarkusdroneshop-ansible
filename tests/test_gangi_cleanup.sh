#!/usr/bin/env bash
# gangi.sh の deploy: quay.io のイメージを指定して適用することと、取得できないときに適用しないことを試す (偽の oc)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/src/deploy"
printf '  GANGI_ALLOWED_HOSTS: ""\n          image: quay.io/nmushino/gangi:latest\n          image: quay.io/nmushino/gangi-recorder:latest\n' > "$W/src/deploy/openshift.yaml"
printf '#!/bin/bash\necho secret\n' > "$W/bin/python3"
cat > "$W/bin/oc" <<'OC'
#!/bin/bash
echo "$*" >> "$OC_LOG"
case "$*" in
    "image info"*) [ -z "${NO_IMAGE:-}" ] || exit 1 ;;
    *jsonpath*) echo aGVsbG8= ;;
    "create secret"*) cat >/dev/null ;;
    "apply"*) cat >> "$OC_LOG" ;;
esac
exit 0
OC
chmod +x "$W/bin/"*
fn() { sed -n "/^$1() {/,/^}/p" "$ROOT/script/gangi.sh"; }
cat > "$W/run.sh" <<EOS
set -euo pipefail
SRC="$W/src"; NS=n; APP=a; KC_NS=k; REALM=r; VERSION=1.2.3; REGISTRY=quay.io/example; BLUE=; GREEN=; RED=; YELLOW=; RESET=
allowed_hosts() { echo host; }
ensure_oidc() { :; }
$(fn show_url)
$(fn deploy)
deploy
EOS
o="$(OC_LOG="$W/log" PATH="$W/bin:$PATH" bash "$W/run.sh" 2>&1)"; rc=$?
check "終了コードは 0" test "$rc" = 0
check "unbound variable を出さない" bash -c '! grep -q "unbound variable" <<<"$1"' _ "$o"
check "指定したイメージを適用する" grep -q "image: quay.io/example/gangi-recorder:1.2.3" "$W/log"
check "クラスタではビルドしない" bash -c '! grep -q start-build "$1"' _ "$W/log"
: > "$W/log"
OC_LOG="$W/log" NO_IMAGE=1 PATH="$W/bin:$PATH" bash "$W/run.sh" >/dev/null 2>&1; rc=$?
check "イメージが無ければ失敗する" test "$rc" != 0
check "イメージが無ければ適用しない" bash -c '! grep -q "^apply" "$1"' _ "$W/log"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
