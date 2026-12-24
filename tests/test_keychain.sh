#!/usr/bin/env bash
# 認証情報の分離: keychain:<名前> の解決・未登録の検出・ログの伏せ字・値を画面に出さないことを、偽の security で試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state" "$W/store"
cat > "$W/bin/security" <<'S'
#!/bin/bash
# 偽のキーチェーン: $STORE/<account> にファイルで持つ
sub="$1"; shift; svc=""; acct=""; val=""; show=0
while [ $# -gt 0 ]; do case "$1" in -s) svc="$2"; shift 2;; -a) acct="$2"; shift 2;; -w) if [ "$sub" = add-generic-password ]; then val="$2"; shift 2; else show=1; shift; fi;; -U) shift;; *) shift;; esac; done
case "$sub" in
  find-generic-password) [ -f "$STORE/$acct" ] || exit 44; [ "$show" = 1 ] && cat "$STORE/$acct"; exit 0 ;;
  add-generic-password) printf '%s' "$val" > "$STORE/$acct" ;;
  delete-generic-password) [ -f "$STORE/$acct" ] || exit 44; rm -f "$STORE/$acct" ;;
esac
S
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo https://api.ocp.aaaaa.sandbox1.opentlc.com:6443;; whoami) echo u;; esac\n' > "$W/bin/oc"
chmod +x "$W/bin/"*
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_A_TOKEN=keychain:site-a-token\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" STORE="$W/store" DRONESHOP_STATE_DIR="$W/state" NO_COLOR=1 "$@" 2>&1 </dev/null; echo "rc=$?"; }
D="$ROOT/droneshop.sh"

o="$(run "$D" keychain list --config "$W/c.env")"
check "list: 未登録を知らせる" grep -q "site-a-token (未登録)" <<<"$o"
o="$(run "$D" status --config "$W/c.env")"
check "未登録のまま実行すると、登録の方法を示して、失敗する" bash -c "grep -q './droneshop.sh keychain set site-a-token' <<<'$o' && grep -q 'rc=1' <<<'$o'"
# 登録 (端末入力は、テストでは使えないので、関数を直接呼ぶ)
env PATH="$W/bin:$PATH" STORE="$W/store" bash -c ". '$ROOT/script/lib/keychain.sh'; kc_set site-a-token 'S3cret-VALUE-9'"
o="$(run "$D" keychain list --config "$W/c.env")"
check "登録後の list は ✓" grep -q "✓ SITE_A_TOKEN → site-a-token" <<<"$o"
o="$(run "$D" keychain check site-a-token)"
check "check: 文字数だけを出し、値は出さない" bash -c "grep -q '14 文字' <<<'$o' && ! grep -q 'S3cret' <<<'$o'"
o="$(run "$D" keychain list --config "$W/c.env")"
check "list: 値を出さない" bash -c "! grep -q 'S3cret' <<<'$o'"
# 解決と伏せ字
o="$(env PATH="$W/bin:$PATH" STORE="$W/store" bash -c ". '$ROOT/script/lib/keychain.sh'; export T=keychain:site-a-token; resolve_keychain_vars; echo \"got=\$T\"; echo 'token is S3cret-VALUE-9 and sha256~abcDEF123_x end' | redact; cleanup_keychain")"
check "keychain:<名前> を、値に置き換える" grep -q "got=S3cret-VALUE-9" <<<"$o"
check "ログ: 登録した値を ******** にする" grep -qF "token is ******** and" <<<"$o"
check "ログ: sha256~… を伏せる" grep -qF "sha256~******** end" <<<"$o"
check "一時ファイルは、終了後に残らない" bash -c "! ls \${TMPDIR:-/tmp}/droneshop-redact.* >/dev/null 2>&1"
# ステージのログに値が残らない
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_A_TOKEN=keychain:site-a-token\n' > "$W/c.env"
o="$(run env DRONESHOP_TEST_PLAN='test-leak:A' "$D" up --config "$W/c.env")"
check "ステージの出力 (画面) に、値が出ない" bash -c '! grep -q S3cret <<<"$0" && grep -qF "leak: ********" <<<"$0"' "$o"
check "ステージのログファイルにも、値が残らない" bash -c "! grep -rq 'S3cret' '$W/state/logs'"
o="$(run "$D" keychain delete site-a-token)"
check "delete: 消せる" grep -q "削除しました" <<<"$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
