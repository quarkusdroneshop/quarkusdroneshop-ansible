#!/usr/bin/env bash
# playbooks/update-apps.yml: 偽の droneshop.sh で、渡す引数と環境変数を確かめる。クラスタには接続しない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v ansible-playbook >/dev/null || { echo "  SKIP ansible-playbook がありません"; exit 0; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
mkdir -p "$T/playbooks"; cp "$ROOT/playbooks/update-apps.yml" "$T/playbooks/"
cat > "$T/droneshop.sh" <<'FAKE'
#!/bin/sh
echo "$* c=$UPDATE_CONSOLE_VERSION g=$UPDATE_GANGI_VERSION y=$UPDATE_YATA_VERSION req=$YATA_REQUIRED" > "$(dirname "$0")/log"
exit ${FAKE_RC:-0}
FAKE
chmod +x "$T/droneshop.sh"
run() { ansible-playbook -i localhost, "$T/playbooks/update-apps.yml" "$@" >"$T/out" 2>&1; }

run; check "既定は 3 つ" grep -qx 'up --only console,gangi,yata c= g= y= req=1' "$T/log"
run -e apps=console,yata -e console_tag=0.3.0 -e yata_tag=33cceca
check "一部と、タグを指定できる" grep -qx 'up --only console,yata c=0.3.0 g= y=33cceca req=1' "$T/log"
run --check; check "--check は、dry-run になる" grep -q -- '--dry-run' "$T/log"
rm "$T/log"; run -e apps=rhdh; check "知らない対象は、止める" test $? != 0 -a ! -f "$T/log"
run -e 'gangi_tag=a;b'; check "不正なタグは、止める" test $? != 0 -a ! -f "$T/log"
FAKE_RC=1 run; check "失敗は、失敗として返す" test $? != 0
# droneshop.sh は、指定されたタグを clusters.env より優先する
snippet="$(sed -n '/^for _a in CONSOLE:/,/^done/p' "$ROOT/droneshop.sh")"
v="$(GANGI_VERSION=fromfile UPDATE_GANGI_VERSION=0.4.0 UPDATE_CONSOLE_VERSION= bash -c "$snippet"'; echo "$GANGI_VERSION ${DATAMESH_CONSOLE_VERSION:-none}"')"
check "指定したタグが優先" test "$v" = "0.4.0 none"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
