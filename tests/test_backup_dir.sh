#!/usr/bin/env bash
# 構築と復元が使うバックアップのフォルダの選び方
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/script/lib/backup-dir.sh"
ok=0; ng=0
check() { if [ "$2" = "$3" ]; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1: $2"; fi; }
W="$(mktemp -d)/b k"; mkdir -p "$W"
check "日時のフォルダが無ければ直下" "$(latest_backup_dir "$W")" "$W"
check "フォルダ自体が無くても直下を返す" "$(latest_backup_dir "$W/none")" "$W/none"
mkdir -p "$W/20261228-100000" "$W/20261228-120000" "$W/20261229-000000" "$W/openmetadata"
check "印が無いフォルダは使わない" "$(latest_backup_dir "$W")" "$W"
: > "$W/20261228-100000/.complete"; : > "$W/20261228-120000/.complete"
check "成功した中で、いちばん新しいもの" "$(latest_backup_dir "$W")" "$W/20261228-120000"
command rm -rf "$(dirname "$W")"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
