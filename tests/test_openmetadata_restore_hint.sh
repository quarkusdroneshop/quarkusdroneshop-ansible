#!/usr/bin/env bash
# openmetadata.sh deploy は自動復元せず、バックアップがあるときだけ復元コマンドを案内する
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; S="$ROOT/script/openmetadata.sh"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
sed -n '/^_restore_hint() {/,/^}/p' "$S" > "$W/f.sh"
hint() { BACKUP_DIR="$W/b" bash -c '. "$1"; _restore_hint' _ "$W/f.sh"; }
check "バックアップが無ければ何も出さない" [ -z "$(hint)" ]
mkdir -p "$W/b/openmetadata"; : > "$W/b/openmetadata/mysql-all.sql.gz"
check "あれば om-secrets,om の復元コマンドを出す" grep -q 'only om-secrets,om --apply' <<<"$(hint)"
check "deploy は restore_data を呼ばない" bash -c "! sed -n '/^deploy() {/,/^}/p' '$S' | grep -q restore_data"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
