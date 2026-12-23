#!/usr/bin/env bash
# droneshop.sh init の続き (init_aws_github / write_aws_profile: AWS の認証情報と GitHub 認証の確認) を、関数だけ取り出して試す。
# 本物の AWS にも GitHub にも、~/.aws にも触らない (認証情報ファイルは、一時ファイル)。
#   使い方: ./tests/test_init_aws.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
{ sed -n '/^write_aws_profile() {/,/^}/p' "$ROOT/droneshop.sh"; sed -n '/^init_aws_github() {/,/^}/p' "$ROOT/droneshop.sh"; } > "$W/fn.sh"
mkdir "$W/bin"
cat > "$W/bin/aws" <<'S'
#!/bin/sh
case "$*" in *"--profile droneshop-"*|*"--profile good"*) echo 111122223333; exit 0 ;; esac
echo "The config profile ($*) could not be found" >&2; exit 255
S
cat > "$W/bin/gh" <<'S'
#!/bin/sh
[ "$1 $2" = "auth status" ] && exit "${FAKE_GH_RC:-0}"
exit 0
S
chmod +x "$W/bin/aws" "$W/bin/gh"
SITES_IN="A B"
# run <標準入力> [環境変数...] : 画面の出力と INIT_EXTRA を返す。認証情報ファイルは $W/creds
run() { local input="$1"; shift
    command rm -f "$W/creds"
    printf '%b' "$input" | env -u GITHUB_TOKEN PATH="$W/bin:$PATH" AWS_SHARED_CREDENTIALS_FILE="$W/creds" "$@" bash -c '
        ok() { echo "OK: $*"; }; warn() { echo "WARN: $*"; }
        site_cfg() { local v="SITE_${1}_${2}"; echo "${!v:-}"; }
        site_lower() { case "$1" in A) echo asite ;; B) echo bsite ;; esac; }
        . "'"$W"'/fn.sh"; init_aws_github "'"$SITES_IN"'"; echo "EXTRA<<"; printf "%s" "$INIT_EXTRA"; echo ">>"' 2>&1; }
extra() { sed -n '/EXTRA<</,/>>/p' <<<"$1"; }

o="$(run '\n' FAKE_GH_RC=0)"
check "サイズが空なら、何も書かない" bash -c "! grep -q 'DISK_SIZE_GB=' <<<'$(extra "$o")'"

# A: キーを入れる / B: 空 Enter → 既存プロファイル名 good
o="$(run '200\nAKIATESTKEY0000001\nSECRETVALUE-xyz-123\n\ngood\n' FAKE_GH_RC=0)"
check "サイズ・プロファイルを書く (A=droneshop-asite、B=good)" bash -c "e='$(extra "$o")'; grep -q 'DISK_SIZE_GB=200' <<<\"\$e\" && grep -q 'SITE_A_AWS_PROFILE=droneshop-asite' <<<\"\$e\" && grep -q 'SITE_B_AWS_PROFILE=good' <<<\"\$e\""
check "キーを、認証情報ファイルのプロファイルに保存する" bash -c "grep -q '^\[droneshop-asite\]' '$W/creds' && grep -q 'aws_access_key_id *= *AKIATESTKEY0000001' '$W/creds' && grep -q 'aws_secret_access_key *= *SECRETVALUE-xyz-123' '$W/creds'"
check "認証情報ファイルは 0600" bash -c "[ \"\$(stat -f %Lp '$W/creds' 2>/dev/null || stat -c %a '$W/creds')\" = 600 ]"
check "Secret Access Key を、画面にも INIT_EXTRA にも出さない" bash -c "! grep -q 'SECRETVALUE-xyz-123' <<<'$o'"
check "Access Key ID も、INIT_EXTRA (clusters.env に書く行) に入れない" bash -c "! grep -q 'AKIATESTKEY0000001' <<<'$(extra "$o")'"
check "プロファイルで AWS に接続できたら、アカウントを表示する" grep -q "アカウント 111122223333" <<<"$o"

# 既存のキーを壊さない: 別のプロファイルを残したまま追記する
command rm -f "$W/creds"
printf '[other]\naws_access_key_id = KEEP\naws_secret_access_key = KEEPSECRET\n' > "$W/creds"
printf '%b' '200\nAKIAX\nSEC\n\n\n' | env -u GITHUB_TOKEN PATH="$W/bin:$PATH" AWS_SHARED_CREDENTIALS_FILE="$W/creds" bash -c '
    ok() { :; }; warn() { :; }; site_cfg() { echo ""; }; site_lower() { echo asite; }
    . "'"$W"'/fn.sh"; init_aws_github "A"' >/dev/null 2>&1
check "既存の別プロファイルを残す" bash -c "grep -q '^\[other\]' '$W/creds' && grep -q 'KEEPSECRET' '$W/creds' && grep -q '^\[droneshop-asite\]' '$W/creds'"

o="$(run '100\nAKIAX\n\n\n\n' FAKE_GH_RC=0)"
check "Secret Access Key が空なら、そのサイトは飛ばす" bash -c "grep -q 'WARN:.*Secret Access Key が空' <<<'$o' && ! grep -q 'SITE_A_AWS_PROFILE' <<<'$(extra "$o")'"
o="$(run '100\n\nbad\n\n' FAKE_GH_RC=0)"
check "接続できない既存プロファイルは、警告して、名前は保存する" bash -c "grep -q 'WARN:.*接続できませんでした' <<<'$o' && grep -q 'SITE_A_AWS_PROFILE=bad' <<<'$(extra "$o")'"
o="$(run 'abc\n' FAKE_GH_RC=0)"
check "整数でないサイズは、飛ばす" grep -q "整数ではない" <<<"$o"
o="$(run '\n' FAKE_GH_RC=0)"
check "gh ログイン済みなら、OK を出す" grep -q "gh: ログイン済み" <<<"$o"
o="$(run '\n' FAKE_GH_RC=1)"
check "GitHub の認証が無ければ、案内を出す" grep -q "gh auth login" <<<"$o"
o="$(run '\n' GITHUB_TOKEN=x FAKE_GH_RC=1)"
check "GITHUB_TOKEN があれば、OK (値は保存しない)" bash -c "grep -q 'GITHUB_TOKEN: 環境変数' <<<'$o'"
check "AWS のキーを、コマンドの引数に載せていない (環境変数で渡す)" bash -c "! sed -n '/^write_aws_profile() {/,/^}/p' '$ROOT/droneshop.sh' | grep -qE 'aws configure|--secret|\"\\\$3\" *\$|python3 -c'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
