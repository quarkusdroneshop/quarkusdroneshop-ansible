#!/usr/bin/env bash
# openmetadata_db の抽出: バイナリを含んでも最後まで取り出し、途中で切れたダンプは失敗にする
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; S="$ROOT/script/restore-from-backup.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^om_extract() {/,/^}/p' "$S" > "$W/f.sh"
{ echo '/*!40014 SET FOREIGN_KEY_CHECKS=0 */;'; echo '-- Current Database: `other`'; echo 'x'; echo '-- Current Database: `openmetadata_db`'; echo 'CREATE TABLE t (a int);'
  printf "INSERT INTO t VALUES ('\\377\\376\\200');\n"; echo 'LAST;'; echo '-- Dump completed on 2026'; } > "$W/d.sql"
gzip -c "$W/d.sql" > "$W/ok.gz"; head -6 "$W/d.sql" | gzip -c > "$W/cut.gz"
ex() { LANG=ja_JP.UTF-8 bash -c 'export LC_ALL=C; . "$1"; om_extract "$2" "$3"' _ "$W/f.sh" "$1" "$W/out"; }
ex "$W/ok.gz"; r=$?
check "バイナリを含んでも最後まで取り出す" bash -c "[ $r = 0 ] && LC_ALL=C grep -q '^LAST;' '$W/out' && ! grep -q '^x$' '$W/out'"
check "先頭の設定を残す" grep -aq 'FOREIGN_KEY_CHECKS=0' "$W/out"
ex "$W/cut.gz"; r=$?
check "途中で切れたダンプは失敗" [ $r != 0 ]
check "スクリプトは LC_ALL=C にしている" grep -qx 'export LC_ALL=C' "$S"
# Pod の中での流し込み (偽の ocs: ローカルで実行する)
sed -n '/^om_import() {/,/^}/p' "$S" > "$W/i.sh"
mkdir -p "$W/bin"
printf '#!/bin/sh\ncat > "%s/imported"; exit $MYSQL_RC\n' "$W" > "$W/bin/mysql"
printf '#!/bin/sh\nshasum -a 256 "$@"\n' > "$W/bin/sha256sum"; chmod +x "$W/bin/mysql" "$W/bin/sha256sum"
: > "$W/pw"
im() { command rm -f "$W/imported"; MYSQL_RC=$1 PATH="$W/bin:$PATH" MYSQL_ROOT_PASSWORD_FILE="$W/pw" W="$W" bash -c '
  . "$1"; NS_OM=om; OM_IMPORT_INTERVAL=1; OM_IMPORT_TRIES=20; warn() { echo "$*"; }
  ocs() { while [ "$1" != -- ]; do shift; done; shift
    if [ "$1" = sh ]; then sh -c "$(printf %s "$3" | sed "s|/tmp/om\.|$W/om.|g")"; else "$1" $(printf %s "${*:2}" | sed "s|/tmp/om\.|$W/om.|g"); fi; }
  om_import "$2"' _ "$W/i.sh" "$W/d.sql" >/dev/null 2>&1; }
im 0; r=$?
check "Pod の中で流し込み、内容が一致する" bash -c "[ $r = 0 ] && cmp -s '$W/d.sql' '$W/imported'"
im 1; r=$?
check "mysql の失敗は失敗にする" [ $r != 0 ]
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
