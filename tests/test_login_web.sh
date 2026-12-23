#!/usr/bin/env bash
# droneshop.sh の「ブラウザでログイン」(oc login --web) を、偽の oc で試す。クラスターにもブラウザにも、触らない。
# kubeconfig の置き場は、DRONESHOP_STATE_DIR で、一時ディレクトリにする (本物の .droneshop は、触らない)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
echo "oc $*" >> "$FAKE_LOG"
case "$*" in
  "whoami --show-server") echo "https://other.example:6443" ;;
  whoami) echo fake-user ;;
  *login*--web*) exit "${FAKE_WEB_RC:-0}" ;;
  *login*) exit "${FAKE_LOGIN_RC:-0}" ;;
esac
S
chmod +x "$W/bin/oc"
API="https://api.ocp.aaaaa.sandbox1.opentlc.com:6443"
printf 'SITES="A"\nSITE_A_API=%s\n' "$API" > "$W/c.env"
run() { : > "$W/log"; env PATH="$W/bin:$PATH" FAKE_LOG="$W/log" DRONESHOP_STATE_DIR="$W/state" "$@" 2>&1; }
# init: サイト A だけ答える (B・C・DH は空 Enter)。そのあと、ディスクのサイズ (空)
init_in() { printf '%s\n%s\n\n\n\n\n' "$API" "$1"; }
has() { grep -q -- "$1" "$W/log"; }
export -f has 2>/dev/null; export W

o="$(init_in 1 | run "$ROOT/droneshop.sh" init --config "$W/new.env")"
check "init: 1 (ブラウザでログイン) は、oc login --web を呼ぶ" has "oc login $API --web --insecure-skip-tls-verify=true"
check "init: ブラウザでは、パスワードもトークンも、聞かない" bash -c "! grep -q -- '--token\|-u admin' '$W/log'"
check "init: ログイン成功を表示し、設定ファイルを作る" bash -c "grep -q 'SITE_A_API=$API' '$W/new.env' && grep -q 'SITE_A_KUBECONFIG=$W/state/kubeconfig-A' '$W/new.env'"
check "init: kubeconfig は 0600" bash -c "[ \"\$(stat -f %Lp '$W/state/kubeconfig-A' 2>/dev/null || stat -c %a '$W/state/kubeconfig-A')\" = 600 ]"
check "init: 認証方法の案内は、1) ブラウザでログイン" grep -q "1) ブラウザでログイン  2) ユーザー/パスワード  3) トークン" <<<"$o"

o="$(init_in "" | run "$ROOT/droneshop.sh" init --config "$W/new1.env")"
check "init: 空 Enter (既定) も、ブラウザでログイン" has "oc login $API --web"

o="$(init_in 1 | run env FAKE_WEB_RC=1 "$ROOT/droneshop.sh" init --config "$W/new2.env")"
check "init: ブラウザが失敗したら、ユーザー/パスワードに切り替える" bash -c "grep -q 'oc login $API --web' '$W/log' && grep -q 'oc login $API -u admin' '$W/log'"
check "init: 切り替えたことを警告する" grep -q "ユーザー/パスワードに切り替えます" <<<"$o"

o="$(init_in 2 | run "$ROOT/droneshop.sh" init --config "$W/new3.env")"
check "init: 2 (ユーザー/パスワード) は、--web を使わない" bash -c "! grep -q -- '--web' '$W/log' && grep -q 'oc login $API -u admin' '$W/log'"

# login (端末が要るので、疑似端末で試す。標準入力は閉じ、4 秒で打ち切る (pty が閉じない環境があるため))
ptyrun() { : > "$W/log"; PATH="$W/bin:$PATH" FAKE_LOG="$W/log" DRONESHOP_STATE_DIR="$W/state" \
    python3 -c 'import pty,sys,signal; signal.alarm(4); sys.exit(pty.spawn(sys.argv[1:]) >> 8)' "$@" </dev/null 2>&1; }
fresh() { command rm -f "$W/state/kubeconfig-A"; }
fresh; ptyrun "$ROOT/droneshop.sh" login --config "$W/c.env" >/dev/null
check "login: 認証情報が未設定なら、既定でブラウザ (--web)" has "oc login $API --web"
fresh; ptyrun env FAKE_WEB_RC=1 "$ROOT/droneshop.sh" login --config "$W/c.env" >/dev/null
check "login: ブラウザが失敗したら、パスワードの入力に進む" bash -c "grep -q 'oc login $API --web' '$W/log' && grep -q 'oc login $API -u admin' '$W/log'"
fresh; ptyrun env LOGIN_WEB=0 "$ROOT/droneshop.sh" login --config "$W/c.env" >/dev/null
check "login: LOGIN_WEB=0 なら、ブラウザを使わない" bash -c "! grep -q -- '--web' '$W/log' && grep -q 'oc login $API -u admin' '$W/log'"
printf 'SITES="A"\nSITE_A_API=%s\nSITE_A_TOKEN=tok-xyz\n' "$API" > "$W/ct.env"
fresh; ptyrun "$ROOT/droneshop.sh" login --config "$W/ct.env" >/dev/null
check "login: トークンが設定済みなら、既定ではブラウザを使わない" bash -c "! grep -q -- '--web' '$W/log' && grep -q -- '--token=' '$W/log'"
fresh; ptyrun "$ROOT/droneshop.sh" login --web --config "$W/ct.env" >/dev/null
check "login --web は、トークンがあっても、ブラウザを使う" has "oc login $API --web"
o="$(run "$ROOT/droneshop.sh" login --web --dry-run --config "$W/c.env")"
check "dry-run は、ログインしない" bash -c "! grep -q 'oc login' '$W/log'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
