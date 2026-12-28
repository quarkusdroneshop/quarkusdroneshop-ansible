#!/usr/bin/env bash
# バックアップのフォルダを選ぶ。backup-for-rebuild.sh が、最後まで成功した回にだけ .complete を置く
latest_backup_dir() { # <base>: base の中の、いちばん新しい成功した日時のフォルダ。無ければ base
    local base="$1" d found=""
    for d in "$base"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do
        if [ -f "$d/.complete" ]; then found="$d"; fi   # 名前の順 = 日時の順
    done
    echo "${found:-$base}"
}
