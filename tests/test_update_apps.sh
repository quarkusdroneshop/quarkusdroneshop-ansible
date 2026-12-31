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
echo "$* c=$UPDATE_CONSOLE_VERSION g=$UPDATE_GANGI_VERSION y=$UPDATE_YATA_VERSION" > "$(dirname "$0")/log"
exit ${FAKE_RC:-0}
FAKE
chmod +x "$T/droneshop.sh"
run() { ansible-playbook -i localhost, "$T/playbooks/update-apps.yml" "$@" >"$T/out" 2>&1; }

run; check "既定は 3 つ" grep -qx 'update-apps --only console,gangi,yata c= g= y=' "$T/log"
run -e apps=console,yata -e console_tag=0.3.0 -e yata_tag=33cceca
check "一部と、タグを指定できる" grep -qx 'update-apps --only console,yata c=0.3.0 g= y=33cceca' "$T/log"
run --check; check "--check は、dry-run になる" grep -q -- '--dry-run' "$T/log"
rm "$T/log"; run -e apps=rhdh; check "知らない対象は、止める" test $? != 0 -a ! -f "$T/log"
run -e 'gangi_tag=a;b'; check "不正なタグは、止める" test $? != 0 -a ! -f "$T/log"
FAKE_RC=1 run; check "失敗は、失敗として返す" test $? != 0
# droneshop.sh は、指定されたタグを clusters.env より優先する
snippet="$(sed -n '/^for _a in CONSOLE:/,/^done/p' "$ROOT/droneshop.sh")"
v="$(GANGI_VERSION=fromfile UPDATE_GANGI_VERSION=0.4.0 UPDATE_CONSOLE_VERSION= bash -c "$snippet"'; echo "$GANGI_VERSION ${DATAMESH_CONSOLE_VERSION:-none}"')"
check "指定したタグが優先" test "$v" = "0.4.0 none"
# API に届かないときは、接続情報を消さずに、理由を出す
eval "$(sed -n '/^site_login_one() {/,/^}/p' "$ROOT/droneshop.sh")"
site_cfg() { [ "$2" = API ] && echo https://api.gone.example:6443; }
site_kc() { echo "$T/kc"; }
ok_() { :; }; DRY_RUN=0; STATE_DIR="$T/state"; OPT_WEB=0; CONFIG_FILE=x
oc() { echo 'Unable to connect to the server: dial tcp: lookup api.gone.example: no such host'; return 1; }
echo keep > "$T/kc"
o="$(site_login_one A 2>&1)"; rc=$?
check "届かないときは、失敗する" test "$rc" != 0
check "接続できないことを知らせる" grep -q '接続できません' <<<"$o"
check "接続情報は残る" grep -qx keep "$T/kc"
check "update-apps は、DH だけにログインする" bash -c "sed -n '/^    update-apps)/,/;;/p' '$ROOT/droneshop.sh' | grep -q 'OPT_SITES=DH'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
