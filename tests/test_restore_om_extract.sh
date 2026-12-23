#!/usr/bin/env bash
# openmetadata_db の抽出: バイナリを含んでも最後まで取り出し、途中で切れたダンプは失敗にする
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; S="$ROOT/script/restore-from-backup.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^om_extract() {/,/^}/p' "$S" > "$W/f.sh"
{ echo '-- Current Database: `other`'; echo 'x'; echo '-- Current Database: `openmetadata_db`'; echo 'CREATE TABLE t (a int);'
  printf "INSERT INTO t VALUES ('\\377\\376\\200');\n"; echo 'LAST;'; echo '-- Dump completed on 2026'; } > "$W/d.sql"
gzip -c "$W/d.sql" > "$W/ok.gz"; head -5 "$W/d.sql" | gzip -c > "$W/cut.gz"
ex() { LANG=ja_JP.UTF-8 bash -c 'export LC_ALL=C; . "$1"; om_extract "$2" "$3"' _ "$W/f.sh" "$1" "$W/out"; }
ex "$W/ok.gz"; r=$?
check "バイナリを含んでも最後まで取り出す" bash -c "[ $r = 0 ] && LC_ALL=C grep -q '^LAST;' '$W/out' && ! grep -q '^x$' '$W/out'"
ex "$W/cut.gz"; r=$?
check "途中で切れたダンプは失敗" [ $r != 0 ]
check "スクリプトは LC_ALL=C にしている" grep -qx 'export LC_ALL=C' "$S"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
