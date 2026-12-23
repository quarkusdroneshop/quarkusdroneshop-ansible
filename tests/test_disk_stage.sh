#!/usr/bin/env bash
# droneshop.sh up の disk ステージ (ノードのルートディスクの拡張) を、dry-run で試す。クラスターにも AWS にも、触らない。
#   使い方: ./tests/test_disk_stage.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env -u AWS_PROFILE -u AWS_ACCESS_KEY_ID "$@" "$ROOT/droneshop.sh" up --only disk --dry-run --config "$W/c.env" 2>&1; }
check "disk は、login の次、monitoring の前にある" bash -c "'$ROOT/droneshop.sh' stages | sed -n 's/^up: *//p' | grep -q '^login disk monitoring '"
check "DISK_SIZE_GB が無ければ、飛ばす" bash -c "$(declare -f run); W='$W'; ROOT='$ROOT'; run | grep -q 'DISK_SIZE_GB が未設定'"
check "AWS の認証情報が無ければ、警告して飛ばす" bash -c "$(declare -f run); W='$W'; ROOT='$ROOT'; run DISK_SIZE_GB=200 | grep -q '認証情報'"
check "プロファイルがあれば、node-disk-expand.sh を APPLY=1 ONLY_GROW=1 で呼ぶ" bash -c "$(declare -f run); W='$W'; ROOT='$ROOT'; run DISK_SIZE_GB=200 SITE_A_AWS_PROFILE=p | grep -q 'AWS_PROFILE=p SIZE=200 APPLY=1 ONLY_GROW=1'"
check "ONLY_GROW=1 は、足りていれば何もしない (縮小のエラーにしない)" bash -c "grep -q 'ONLY_GROW:-0.*= 1 \] && \[ \"\$CUR_SIZE\" -ge' '$ROOT/script/node-disk-expand.sh'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
