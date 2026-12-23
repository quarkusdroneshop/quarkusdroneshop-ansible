#!/usr/bin/env bash
# script/node-disk-expand.sh を、偽の oc / aws で試す。クラスターにも AWS にも触れない。
#  - ノード内では、/sysroot (読み取り専用) ではなく /var を xfs_growfs する
#  - EBS が指定サイズ以上でも、ノード内のファイルシステムが広がっていなければ、続けて広げる (ONLY_GROW=1 でも)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
API="https://api.ocp.aaaaa.sandbox1.opentlc.com:6443"
cat > "$W/bin/oc" <<S
#!/bin/bash
case "\$*" in
 "whoami --show-server") echo "$API" ;;
 whoami) echo admin ;;
 "get nodes -o name") echo node/n1 ;;
 *providerID*) echo "aws:///us-east-2a/i-0abc" ;;
 *region*) echo us-east-2 ;;
 *debug*)
   echo "debug \$*" >> "\$FAKE_LOG"
   case "\$*" in
     *"df -BG"*) echo "\${FAKE_FS_GB:-99}G" ;;
     *growpart*) echo "grow-script: \$*" >> "\$FAKE_LOG" ;;
     *) echo "/dev/x 100G 31G 69G 32% /sysroot" ;;
   esac ;;
esac
S
cat > "$W/bin/aws" <<'S'
#!/bin/bash
case "$*" in
 *sts*) echo 111122223333 ;;
 *RootDeviceName*) echo /dev/xvda ;;
 *VolumeId*) echo vol-0abc ;;
 *"Volumes[0].Size"*) if [ -f "$FAKE_LOG.mod" ]; then echo 250; else echo "${FAKE_EBS_GB:-250}"; fi ;;
 *describe-volumes-modifications*) echo "completed 100" ;;
 *modify-volume*) echo "modify $*" >> "$FAKE_LOG"; : > "$FAKE_LOG.mod" ;;
esac
S
chmod +x "$W/bin/"*
run() { : > "$W/log"; command rm -f "$W/log.mod"; env PATH="$W/bin:$PATH" FAKE_LOG="$W/log" CLUSTER_GUARD_DIR="$W/state" ACCEPT_CLUSTER_CHANGE=1 AWS_PROFILE=p SIZE=250 "$@" "$ROOT/script/node-disk-expand.sh" 2>&1; }

check "スクリプトの xfs_growfs は /var (/sysroot ではない)" bash -c "grep -q '^xfs_growfs /var' '$ROOT/script/node-disk-expand.sh' && ! grep -q '^xfs_growfs /sysroot' '$ROOT/script/node-disk-expand.sh'"
o="$(run APPLY=1 ONLY_GROW=1 FAKE_EBS_GB=250 FAKE_FS_GB=99)"
check "EBS が 250 でも、ノード内が 99G なら、ONLY_GROW=1 でも続けて広げる" bash -c "grep -q 'grow-script' '$W/log' && ! grep -q '何もしません' <<<'$o'"
check "EBS が足りているときは、modify-volume を呼ばない" bash -c "! grep -q '^modify' '$W/log'"
o="$(run APPLY=1 ONLY_GROW=1 FAKE_EBS_GB=250 FAKE_FS_GB=249)"
check "ノード内も 249G (指定の 95% 以上) なら、何もしない" bash -c "grep -q '何もしません' <<<'$o' && ! grep -q 'grow-script' '$W/log'"
o="$(run APPLY=1 ONLY_GROW=1 FAKE_EBS_GB=100 FAKE_FS_GB=99)"
check "EBS が足りなければ、modify-volume を呼んで広げる" bash -c "grep -q '^modify' '$W/log' && grep -q 'grow-script' '$W/log'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
