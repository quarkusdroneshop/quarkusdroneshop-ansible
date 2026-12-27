#!/usr/bin/env bash
# production-oidc.sh の確認の省略と、droneshop.sh からの呼び出しを確かめる
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; W=$(mktemp -d); ok=0; ng=0
check() { if "${@:2}"; then echo "  OK   $1"; ok=$((ok+1)); else echo "  NG   $1"; ng=$((ng+1)); fi; }
mkdir -p "$W/bin"
# oc は接続先の表示までに必要な値だけを返し、Secret の読み出しで失敗させる (Keycloak には接続しない)
cat > "$W/bin/oc" <<'OC'
#!/usr/bin/env bash
case "$*" in *"get secret"*) exit 1 ;; *) echo x.example ;; esac
OC
chmod +x "$W/bin/oc"
echo no | PATH="$W/bin:$PATH" "$ROOT/script/production-oidc.sh" > "$W/out" 2>&1
check "手で実行すると確認し、no で中止する" grep -q 中止しました "$W/out"
ASSUME_YES=1 PATH="$W/bin:$PATH" "$ROOT/script/production-oidc.sh" > "$W/out" 2>&1 </dev/null
check "ASSUME_YES=1 では確認せずに進む" bash -c "! grep -q 中止しました '$W/out'"
check "cicd ステージ (B) から呼ぶ" bash -c "sed -n '/^        cicd)/,/;;/p' '$ROOT/droneshop.sh' | grep -q production-oidc.sh"
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
