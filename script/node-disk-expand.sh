#!/bin/bash
set -euo pipefail
# =============================================================================
# Script Name: node-disk-expand.sh
# Description: OpenShift のノードのルートディスク (AWS の EBS) を、1 コマンドで広げる。
#                1. ノードの providerID から、インスタンスとルートボリュームを探す
#                2. EBS を指定サイズに拡張 (aws ec2 modify-volume)
#                3. 拡張が反映されるのを待つ
#                4. ノードの中で、パーティションとファイルシステムを広げる
#                   (growpart + xfs_growfs。再起動も Pod の停止も要らない)
#
#              安全のため:
#                - 既定は計画の表示だけ (APPLY=1 で実行)
#                - 縮小はしない (指定サイズが今のサイズ以下なら、止まる)
#                - AWS の認証情報は、明示したものだけを使う。AWS_PROFILE か、
#                  AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY を指定していないときは、止まる
#                  (ローカルの既定のプロファイルで、別アカウントの EBS を触らないため)
#                - 接続先の取り違えは、cluster-guard.sh が止める
#                - 途中で止まっても、もう一度実行すれば、続きから進む
#                  (EBS が拡張済みなら、拡張は飛ばして、ノードの中だけを広げる)
#
# Usage:
#   export AWS_PROFILE=<そのクラスターのアカウントのプロファイル>      # または、AWS_ACCESS_KEY_ID など
#   KUBECONFIG=.droneshop/kubeconfig-C SIZE=200 ./script/node-disk-expand.sh           # 計画の表示だけ
#   KUBECONFIG=.droneshop/kubeconfig-C SIZE=200 APPLY=1 ./script/node-disk-expand.sh   # 実行
#
#   SIZE=200        拡張後のサイズ (GiB)。必須
#   NODE=<ノード名> 対象ノード (既定: 先頭のノード)
#   AWS_REGION=...  リージョン (既定: ノードの topology.kubernetes.io/region)
#   WAIT=600        EBS の拡張を待つ最大秒数 (既定 600)
#   ONLY_GROW=1     足りていれば、何もせず成功で終わる (縮小のエラーにしない)
#
# Prerequisites:
#   - oc がログイン済みで、`oc debug node` (特権 Pod) を実行できること
#   - aws CLI が使え、ec2:DescribeInstances / DescribeVolumes / ModifyVolume /
#     DescribeVolumesModifications の権限があること
# 注意:
#   - EBS は、拡張のあと、約 6 時間は再変更できない (AWS の制限)
#   - ノードが複数のとき (本番)、1 台ずつ実行する。NODE= で指定する
# =============================================================================

command -v oc  &>/dev/null || { echo "エラー: oc が必要です" >&2; exit 1; }
command -v aws &>/dev/null || { echo "エラー: aws CLI が必要です" >&2; exit 1; }
oc whoami &>/dev/null || { echo "エラー: oc login が必要です" >&2; exit 1; }
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/cluster-guard.sh"; cluster_guard

SIZE="${SIZE:-}"
APPLY="${APPLY:-0}"
WAIT="${WAIT:-600}"
case "$SIZE" in ''|*[!0-9]*) echo "エラー: SIZE=<GiB の整数> を指定してください (例: SIZE=200)" >&2; exit 1 ;; esac
case "$WAIT" in ''|*[!0-9]*) echo "エラー: WAIT は整数 (秒) です" >&2; exit 1 ;; esac

# AWS の認証情報は、明示したものだけ。既定のプロファイルには、頼らない
if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
    echo "エラー: AWS の認証情報が指定されていません。" >&2
    echo "  export AWS_PROFILE=<プロファイル>  または  AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY を設定してください。" >&2
    echo "  (ローカルの既定のプロファイルで、別のアカウントのディスクを触らないための確認です)" >&2
    exit 1
fi

NODE="${NODE:-$(oc get nodes -o name | head -1)}"
NODE="${NODE#node/}"
[ -n "$NODE" ] || { echo "エラー: ノードが見つかりません" >&2; exit 1; }

PROVIDER_ID="$(oc get node "$NODE" -o jsonpath='{.spec.providerID}')"
case "$PROVIDER_ID" in aws:///*) ;; *) echo "エラー: AWS のノードではありません (providerID=${PROVIDER_ID})" >&2; exit 1 ;; esac
INSTANCE_ID="${PROVIDER_ID##*/}"
REGION="${AWS_REGION:-$(oc get node "$NODE" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/region}')}"
[ -n "$REGION" ] || { echo "エラー: リージョンが分かりません。AWS_REGION= で指定してください" >&2; exit 1; }

AWS=(aws --region "$REGION")

echo "接続先: $(oc whoami --show-server)"
echo "ノード: ${NODE}  インスタンス: ${INSTANCE_ID}  リージョン: ${REGION}"
if [ -n "${AWS_PROFILE:-}" ]; then echo "AWS 認証: プロファイル ${AWS_PROFILE}"; else echo "AWS 認証: 環境変数のキー"; fi
. "$(dirname "${BASH_SOURCE[0]}")/lib/clock-check.sh"
clock_skew_check || exit 1
CALLER="$("${AWS[@]}" sts get-caller-identity --query Account --output text 2>&1)" \
    || { echo "エラー: AWS に接続できません: ${CALLER}" >&2; exit 1; }
echo "AWS アカウント: ${CALLER}"

# --- ルートボリュームを探す --------------------------------------------------------------------
ROOT_DEV="$("${AWS[@]}" ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].RootDeviceName' --output text)"
VOL_ID="$("${AWS[@]}" ec2 describe-instances --instance-ids "$INSTANCE_ID" \
    --query "Reservations[0].Instances[0].BlockDeviceMappings[?DeviceName=='${ROOT_DEV}'].Ebs.VolumeId | [0]" --output text)"
case "$VOL_ID" in vol-*) ;; *) echo "エラー: ルートボリュームが見つかりません (ROOT_DEV=${ROOT_DEV})" >&2; exit 1 ;; esac
CUR_SIZE="$("${AWS[@]}" ec2 describe-volumes --volume-ids "$VOL_ID" --query 'Volumes[0].Size' --output text)"
echo "ルートボリューム: ${VOL_ID} (${ROOT_DEV})  今のサイズ: ${CUR_SIZE} GiB  →  ${SIZE} GiB"

# --- ノードの今のディスク ------------------------------------------------------------------------
node_sh() { oc debug "node/${NODE}" --quiet -- chroot /host sh -c "$1" 2>/dev/null; }
echo "--- ノードの今のディスク:"
node_sh 'df -h /sysroot | tail -1; lsblk -o NAME,SIZE,TYPE,MOUNTPOINT | grep -E "sysroot|NAME" | head -3' || true

# 拡張が済んでいるか (この実行の前に、拡張だけ済んでいる場合は、ノードの中だけ広げる)
# ONLY_GROW=1: 足りていれば (今のサイズ >= 指定) 何もせず成功で終わる (droneshop.sh up の disk ステージが使う。縮小のエラーにしない)
# ノードの中のファイルシステムも広がっているか (EBS だけ広がって、中が広がっていない状態を、取りこぼさない)。
# 取れないとき (空) は、広がっていないものとして、続ける。パーティションの前後の分があるので、指定の 95% 以上で、広がっているとみなす
FS_GB="$(node_sh 'df -BG --output=size /var | tail -1' | tr -dc '0-9')"
fs_grown() { [ -n "$FS_GB" ] && [ $((FS_GB * 100)) -ge $((SIZE * 95)) ]; }
if [ "${ONLY_GROW:-0}" = 1 ] && [ "$CUR_SIZE" -ge "$SIZE" ] && fs_grown; then
    echo "ルートボリュームは ${CUR_SIZE} GiB、ノード内のファイルシステムは ${FS_GB} GiB あり、指定 (${SIZE} GiB) 以上です。何もしません"
    exit 0
fi
if [ "$CUR_SIZE" -gt "$SIZE" ]; then
    echo "エラー: 今のサイズ (${CUR_SIZE} GiB) が、指定 (${SIZE} GiB) より大きいです。縮小はできません" >&2; exit 1
fi
NEED_MODIFY=1; [ "$CUR_SIZE" -eq "$SIZE" ] && NEED_MODIFY=0

echo "--- 計画:"
if [ "$NEED_MODIFY" = 1 ]; then
    echo "  1. EBS ${VOL_ID} を ${CUR_SIZE} → ${SIZE} GiB に拡張 (aws ec2 modify-volume。約 6 時間は再変更できません)"
else
    echo "  1. EBS は、すでに ${SIZE} GiB です。拡張は飛ばします"
fi
echo "  2. 反映を待つ (最大 ${WAIT} 秒)"
echo "  3. ノード ${NODE} で、growpart と xfs_growfs を実行 (再起動なし)"

if [ "$APPLY" != 1 ]; then
    echo
    echo "計画の表示だけです。実行するには、APPLY=1 を付けてください。"
    exit 0
fi

# --- 1. 拡張 -----------------------------------------------------------------------------------
if [ "$NEED_MODIFY" = 1 ]; then
    echo "--- EBS を拡張します..."
    if ! OUT="$("${AWS[@]}" ec2 modify-volume --volume-id "$VOL_ID" --size "$SIZE" 2>&1)"; then
        echo "エラー: 拡張に失敗しました: ${OUT}" >&2
        case "$OUT" in *VolumeModificationRateExceeded*) echo "  (前回の変更から約 6 時間は、再変更できません)" >&2 ;; esac
        exit 1
    fi
fi

# --- 2. 反映を待つ -----------------------------------------------------------------------------
echo "--- 反映を待ちます (optimizing か completed になれば、広げられます)..."
waited=0
while :; do
    ST="$("${AWS[@]}" ec2 describe-volumes-modifications --volume-ids "$VOL_ID" \
        --query 'VolumesModifications[0].[ModificationState,Progress]' --output text 2>/dev/null || echo "none 0")"
    state="${ST%%[[:space:]]*}"
    echo "  状態: ${ST}"
    case "$state" in
        optimizing|completed) break ;;
        none|None) [ "$NEED_MODIFY" = 0 ] && break ;;   # 履歴が無い = すでに拡張済み
        failed) echo "エラー: EBS の拡張が失敗しました" >&2; exit 1 ;;
    esac
    [ "$waited" -ge "$WAIT" ] && { echo "エラー: ${WAIT} 秒待っても反映されません。もう一度実行してください (続きから進みます)" >&2; exit 1; }
    sleep 10; waited=$((waited + 10))
done
NOW="$("${AWS[@]}" ec2 describe-volumes --volume-ids "$VOL_ID" --query 'Volumes[0].Size' --output text)"
[ "$NOW" -ge "$SIZE" ] || { echo "エラー: ボリュームが ${NOW} GiB のままです" >&2; exit 1; }

# --- 3. ノードの中を広げる ------------------------------------------------------------------------
echo "--- ノードの中で、パーティションとファイルシステムを広げます..."
oc debug "node/${NODE}" --quiet -- chroot /host sh -c '
set -e
SRC=$(findmnt -no SOURCE /sysroot | sed "s/\[.*//")
PART=$(basename "$SRC")
DISK=$(lsblk -no PKNAME "$SRC" | head -1)
NUM=$(cat "/sys/class/block/${PART}/partition")
echo "  対象: /dev/${DISK} の ${NUM} 番 (${SRC})"
# 空きが無いときは、growpart が NOCHANGE (終了コード 1) で終わる。すでに広がっているので、続ける
growpart "/dev/${DISK}" "$NUM" || true
# /sysroot は、読み取り専用でマウントされており、xfs_growfs が失敗する。/var は、同じファイルシステムの書き込み可能な入口
xfs_growfs /var
' 2>&1 | grep -v "^Starting pod\|^Removing debug\|^To use host" | sed 's/^/  /'

echo "--- 結果:"
node_sh 'df -h /var | tail -1'
echo "完了しました。"
