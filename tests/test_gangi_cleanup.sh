#!/usr/bin/env bash
# gangi.sh の deploy: 成功したら終了コード 0 で、一時フォルダを消すことを試す (偽の oc)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/tmp" "$W/src/deploy" "$W/src/src" "$W/src/recorder"
echo '<p/>' > "$W/src/pom.xml"; echo 'FROM x' > "$W/src/deploy/Dockerfile"; echo '  KAIDAN_ALLOWED_HOSTS: ""' > "$W/src/deploy/openshift.yaml"
printf '#!/bin/bash\necho secret\n' > "$W/bin/python3"
cat > "$W/bin/oc" <<'OC'
#!/bin/bash
case "$*" in *jsonpath*) echo aGVsbG8= ;; "create secret"*|"apply"*) cat >/dev/null ;; esac
exit 0
OC
# macOS の mktemp は TMPDIR を使わないので、作る場所を固定した偽物にする
printf '#!/bin/bash\nmkdir "%s/tmp/build" && echo "%s/tmp/build"\n' "$W" "$W" > "$W/bin/mktemp"
chmod +x "$W/bin/"*
fn() { sed -n "/^$1() {/,/^}/p" "$ROOT/script/gangi.sh"; }
cat > "$W/run.sh" <<EOS
set -euo pipefail
SRC="$W/src"; NS=n; APP=a; KC_NS=k; REALM=r; BLUE=; GREEN=; RED=; YELLOW=; RESET=
allowed_hosts() { echo host; }
ensure_oidc() { :; }
$(fn show_url)
$(fn deploy)
deploy
EOS
o="$(PATH="$W/bin:$PATH" bash "$W/run.sh" 2>&1)"; rc=$?
check "終了コードは 0" test "$rc" = 0
check "unbound variable を出さない" bash -c '! grep -q "unbound variable" <<<"$1"' _ "$o"
check "一時フォルダを消す" test -z "$(ls -A "$W/tmp")"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
