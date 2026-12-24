# 認証情報の分離: パスワードやトークンを、clusters.env に直接書かず、macOS のキーチェーンに入れておき、実行時だけ環境変数に渡す。
#   clusters.env:  SITE_A_TOKEN=keychain:site-a-token     ← 「keychain:<名前>」と書く
#   登録:          ./droneshop.sh keychain set site-a-token   (入力は、画面に出ない)
# 画面・ログ・履歴には、値を出さない (ログは、登録した値と sha256~… を ******** に置き換える)。
# テスト用に、`security` コマンドを PATH で差し替えられる。
KEYCHAIN_SERVICE="${KEYCHAIN_SERVICE:-droneshop}"
SECRET_NAMES=""          # keychain: から解決した変数名 (値は持たない)
SECRET_VALUES_FILE=""    # 伏せる値を 1 行ずつ書いた一時ファイル (600)

kc_get() { security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$1" -w 2>/dev/null; }
kc_has() { security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$1" >/dev/null 2>&1; }
kc_set() { # name [value]  (value 省略時は、画面に出さずに入力を求める)
    local v="${2:-}"
    if [ -z "$v" ]; then
        [ -t 0 ] || { echo "入力は端末から行ってください (値は引数に書かない)" >&2; return 1; }
        printf '%s の値 (入力は表示されません): ' "$1" >&2; IFS= read -rs v; echo >&2
        [ -n "$v" ] || { echo "空の値は登録しません" >&2; return 1; }
    fi
    security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$1" -w "$v" >/dev/null
}
kc_del() { security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$1" >/dev/null 2>&1; }

# 環境変数のうち、値が keychain:<名前> のものを、キーチェーンの値に置き換える。見つからなければ、名前を出して失敗にする
resolve_keychain_vars() {
    local var val name missing=0
    for var in $(compgen -v); do
        val="${!var-}"
        case "$val" in
            keychain:?*)
                name="${val#keychain:}"
                if v="$(kc_get "$name")" && [ -n "$v" ]; then
                    export "$var=$v"
                    SECRET_NAMES="$SECRET_NAMES $var"
                    if [ -z "$SECRET_VALUES_FILE" ]; then
                        SECRET_VALUES_FILE="$(mktemp "${TMPDIR:-/tmp}/droneshop-redact.XXXXXX")"; chmod 600 "$SECRET_VALUES_FILE"
                    fi
                    printf '%s\n' "$v" >> "$SECRET_VALUES_FILE"
                else
                    echo "キーチェーンに '$name' がありません ($var)。./droneshop.sh keychain set $name で登録してください" >&2
                    missing=1
                fi ;;
        esac
    done
    return "$missing"
}

# 標準入力を、1 行ずつ、登録した値と sha256~… を ******** にして出力する
redact() {
    awk -v f="${SECRET_VALUES_FILE:-}" '
    BEGIN { n = 0; if (f != "") while ((getline s < f) > 0) if (length(s) >= 4) sec[++n] = s }
    {
        line = $0
        for (i = 1; i <= n; i++) {
            out = ""
            while ((p = index(line, sec[i])) > 0) { out = out substr(line, 1, p - 1) "********"; line = substr(line, p + length(sec[i])) }
            line = out line
        }
        gsub(/sha256~[A-Za-z0-9_-]+/, "sha256~********", line)
        print line; fflush()
    }'
}
cleanup_keychain() { [ -n "$SECRET_VALUES_FILE" ] && command rm -f "$SECRET_VALUES_FILE"; SECRET_VALUES_FILE=""; }
