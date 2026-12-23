#!/usr/bin/env bash
# droneshop.sh init の続き (init_aws_github: AWS プロファイルと GitHub 認証の確認) を、関数だけ取り出して試す。AWS にも GitHub にも触らない。
#   使い方: ./tests/test_init_aws.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^init_aws_github() {/,/^}/p' "$ROOT/droneshop.sh" > "$W/fn.sh"
mkdir "$W/bin"
cat > "$W/bin/aws" <<'S'
#!/bin/sh
case "$*" in *"--profile good"*) echo 111122223333; exit 0 ;; esac
echo "The config profile ($*) could not be found" >&2; exit 255
S
cat > "$W/bin/gh" <<'S'
#!/bin/sh
[ "$1 $2" = "auth status" ] && exit "${FAKE_GH_RC:-0}"
exit 0
S
chmod +x "$W/bin/aws" "$W/bin/gh"
# run <入力> [環境変数...] : INIT_EXTRA と画面の出力を返す
run() { local input="$1"; shift
    printf '%b' "$input" | env -u GITHUB_TOKEN PATH="$W/bin:$PATH" "$@" bash -c '
        ok() { echo "OK: $*"; }; warn() { echo "WARN: $*"; }
        site_cfg() { local v="SITE_${1}_${2}"; echo "${!v:-}"; }
        . "'"$W"'/fn.sh"; init_aws_github "A B"; echo "EXTRA<<"; printf "%s" "$INIT_EXTRA"; echo ">>"' 2>&1; }
o="$(run '\n' FAKE_GH_RC=0)"
check "サイズが空なら、何も書かない" bash -c "! grep -q 'DISK_SIZE_GB' <<<'$o' || ! sed -n '/EXTRA<</,/>>/p' <<<'$o' | grep -q DISK"
o="$(run '200\ngood\n\n' FAKE_GH_RC=0)"
check "サイズとプロファイルを書く (A=good、B は空で飛ばす)" bash -c "sed -n '/EXTRA<</,/>>/p' <<<'$o' | grep -q 'DISK_SIZE_GB=200' && sed -n '/EXTRA<</,/>>/p' <<<'$o' | grep -q 'SITE_A_AWS_PROFILE=good' && ! sed -n '/EXTRA<</,/>>/p' <<<'$o' | grep -q SITE_B_AWS"
check "プロファイルで AWS に接続できたら、アカウントを表示する" grep -q "アカウント 111122223333" <<<"$o"
o="$(run '100\nbad\nbad\n' FAKE_GH_RC=0)"
check "接続できないプロファイルは、警告して、名前は保存する" bash -c "grep -q 'WARN:.*接続できませんでした' <<<'$o' && sed -n '/EXTRA<</,/>>/p' <<<'$o' | grep -q 'SITE_A_AWS_PROFILE=bad'"
o="$(run 'abc\n' FAKE_GH_RC=0)"
check "整数でないサイズは、飛ばす" grep -q "整数ではない" <<<"$o"
o="$(run '\n' FAKE_GH_RC=0)"
check "gh ログイン済みなら、OK を出す" grep -q "gh: ログイン済み" <<<"$o"
o="$(run '\n' FAKE_GH_RC=1)"
check "GitHub の認証が無ければ、案内を出す" grep -q "gh auth login" <<<"$o"
o="$(run '\n' GITHUB_TOKEN=x FAKE_GH_RC=1)"
check "GITHUB_TOKEN があれば、OK (値は表示も保存もしない)" bash -c "grep -q 'GITHUB_TOKEN: 環境変数' <<<'$o' && ! grep -q 'GITHUB_TOKEN=' <<<'$o'"
check "トークンやキーを、聞いたり書いたりするコードが無い" bash -c "! sed -n '/^init_aws_github() {/,/^}/p' '$ROOT/droneshop.sh' | grep -qiE 'read -rsp|SECRET_ACCESS|ACCESS_KEY_ID|GITHUB_TOKEN='"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
