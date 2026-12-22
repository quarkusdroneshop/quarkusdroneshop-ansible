#!/bin/bash
# ノードのディスクの空きを、ビルドの前に確認する (読み取りだけ。ノードの中には入らない)。
# ビルドは 1〜2GB を使う。ノードが DiskPressure になると、新しい Pod が置けず、Console が止まる (2026-12-22/23 に 2 回起きた)。
#
#   node_disk_guard             空きが DISK_MIN_FREE_GB (既定 20) 未満、または DiskPressure なら、メッセージを出して 1 を返す
#   DISK_MIN_FREE_GB=25         しきい値を変える
#   DISK_GUARD_SKIP=1           確認を飛ばす (警告だけ出す。分かって進めるとき)
# 空きは kubelet の統計 (nodes/<name>/proxy/stats/summary) から読む。読めないノードは、警告して飛ばす。
node_disk_guard() {
    [ "${DISK_GUARD_SKIP:-0}" = "1" ] && { echo -e "${YELLOW:-}ノードのディスク確認を飛ばします (DISK_GUARD_SKIP=1)${RESET:-}" >&2; return 0; }
    local min="${DISK_MIN_FREE_GB:-20}" bad=0 n free pressure
    for n in $(oc get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
        pressure="$(oc get node "$n" -o jsonpath='{.status.conditions[?(@.type=="DiskPressure")].status}' 2>/dev/null || true)"
        if [ "$pressure" = "True" ]; then
            echo -e "${RED:-}ノード ${n} は DiskPressure です。ビルドの前に、終わった Pod などを整理してください${RESET:-}" >&2; bad=1; continue
        fi
        free="$(oc get --raw "/api/v1/nodes/${n}/proxy/stats/summary" 2>/dev/null | python3 -c 'import json,sys
try: print(int(json.load(sys.stdin)["node"]["fs"]["availableBytes"]/2**30))
except Exception: print("")' 2>/dev/null || true)"
        if [ -z "$free" ]; then
            echo -e "${YELLOW:-}ノード ${n} の空きを読めませんでした (確認を飛ばします)${RESET:-}" >&2
        elif [ "$free" -lt "$min" ]; then
            echo -e "${RED:-}ノード ${n} の空きは ${free}GB です (しきい値 ${min}GB)。ビルドで DiskPressure になり、Console が止まる恐れがあります。整理するか、DISK_GUARD_SKIP=1 で分かって進めてください${RESET:-}" >&2; bad=1
        else
            echo -e "${GREEN:-}ノード ${n} の空き: ${free}GB (しきい値 ${min}GB)${RESET:-}"
        fi
    done
    return $bad
}
