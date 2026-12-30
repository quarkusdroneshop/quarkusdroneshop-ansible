#!/usr/bin/env bash
# Pod 上限の引き上げの要否 (_need_max_pods) と、single のディスク確認を 1 回にすることを、偽の oc で試す。
#   使い方: ./tests/test_skip_redundant.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
eval "$(sed -n '/^_need_max_pods() {/,/^}/p' "$ROOT/script/aiagent.sh")"
KC=0; NODES=$'w1 250 True\nw2 250 True'; PODS=$'w1\nw2\nm1'; FAIL=0
oc() {
    case "$2" in
        kubeletconfig) [ "$KC" = 1 ] ;;
        nodes) [ "$FAIL" = 0 ] && printf '%s\n' "$NODES" ;;
        pods) printf '%s\n' "$PODS" ;;
    esac
}
need() { _need_max_pods >/dev/null 2>&1; }
skip() { ! need; }
check "worker に空きがあれば、引き上げない" skip
NODES="w1 120 True"; check "空きが足りなければ、引き上げる" need
NODES="w1 250 False"; check "Ready でない worker は数えない" need
NODES=""; check "worker が無ければ、引き上げる" need
NODES="w1 250 True"; KC=1; check "適用済みなら、これまでどおり待つ" need; KC=0
FAIL=1; check "状態を読めなければ、引き上げる" need; FAIL=0
RAISE_MAX_PODS=1; check "RAISE_MAX_PODS=1 は、必ず引き上げる" need
RAISE_MAX_PODS=0; NODES=""; check "RAISE_MAX_PODS=0 は、引き上げない" skip; unset RAISE_MAX_PODS
printf 'SITES="A B"\nTOPOLOGY=single\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
out="$(env -u AWS_ACCESS_KEY_ID DRONESHOP_STATE_DIR="$W/state" DISK_SIZE_GB=200 SITE_A_AWS_PROFILE=p "$ROOT/droneshop.sh" up --only disk --dry-run --config "$W/c.env" 2>&1)"
check "single のディスク拡張は 1 回だけ" test "$(grep -c 'node-disk-expand.sh' <<<"$out")" = 1
check "ほかのサイトは飛ばすと表示する" grep -q 'ディスクは site=A' <<<"$out"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
