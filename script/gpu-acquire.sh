#!/bin/bash
set -uo pipefail
# =============================================================================
# Script Name: gpu-acquire.sh
# Description: Qwen4-35B-A3B-FP8 用の GPU を確保する。次の順に試す。
#                1. 米国のクラスター (DH) の GPU ノード   (gpu-setup.sh node。タイプ × AZ の MachineSet を順に試す)
#                2. だめなら、APAC のリージョン           (gpu-ec2-vllm.sh up。リージョン × タイプ × AZ の EC2 を順に試す)
#              AI Agent (datamesh-ai-agent-platform の gpu_up) も、同じ順番・同じ候補で確保する。
#
# 既定は、計画の表示だけ。実際に確保するのは APPLY=1 のとき (GPU の課金が始まる)。
#
# Usage:
#   export AWS_PROFILE=droneshop-dhsite
#   export KUBECONFIG=.droneshop/kubeconfig-DH
#   ./script/gpu-acquire.sh                  # 計画の表示
#   APPLY=1 ./script/gpu-acquire.sh          # 確保
#
#   GPU_TYPES     候補のタイプ (既定: g6e.12xlarge g6e.24xlarge p4d.24xlarge)。米国も APAC も、同じ順
#   GPU_ONLY      us か apac を指定すると、片方だけ (既定: 両方、米国が先)
#   ENSURE_HOURS  確保したあと、自動で止まる時間 (EC2 側。既定 4)
# =============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RED="\033[31m"; GREEN="\033[32m"; BLUE="\033[34m"; YELLOW="\033[33m"; RESET="\033[0m"
APPLY="${APPLY:-0}"
export GPU_TYPES="${GPU_TYPES:-g6e.12xlarge g6e.24xlarge p4d.24xlarge}"
GPU_ONLY="${GPU_ONLY:-}"
GPU_SETUP_CMD="${GPU_SETUP_CMD:-$SCRIPT_DIR/gpu-setup.sh}"
GPU_EC2_CMD="${GPU_EC2_CMD:-$SCRIPT_DIR/gpu-ec2-vllm.sh}"
MODEL_NS="${VLLM_NAMESPACE:-ai-model-serving}"
MODEL_DEPLOY="${VLLM_DEPLOYMENT:-vllm-qwen4-35b-a3b}"
case "$GPU_ONLY" in ''|us|apac) ;; *) echo "GPU_ONLY は us か apac です" >&2; exit 1 ;; esac

echo "Qwen4-35B-A3B-FP8 の GPU を確保します。候補のタイプ: ${GPU_TYPES}"
[ "$GPU_ONLY" = apac ] || echo "  1. 米国のクラスター: ${GPU_SETUP_CMD##*/} node (GPU 4 枚以上のノード)"
[ "$GPU_ONLY" = us ]   || echo "  2. APAC の EC2     : ${GPU_EC2_CMD##*/} up (リージョンを順に)"
if [ "$APPLY" != 1 ]; then echo "計画の表示だけです。確保するには、APPLY=1 を付けてください (GPU の課金が始まります)。"; exit 0; fi

if [ "$GPU_ONLY" != apac ]; then
    echo -e "${BLUE}[1/2] 米国のクラスターで、GPU ノードを確保します${RESET}"
    if GPU_INSTANCE_TYPES="$GPU_TYPES" GPU_EXPECTED=4 "$GPU_SETUP_CMD" node; then
        echo -e "${GREEN}米国のクラスターで確保しました。${MODEL_DEPLOY} (${MODEL_NS}) を起動してください。接続先: http://${MODEL_DEPLOY}.${MODEL_NS}.svc.cluster.local:8000/v1 (LLM_MODEL=qwen4-35b-a3b)${RESET}"
        exit 0
    fi
    echo -e "${YELLOW}米国のクラスターでは、確保できませんでした (作った MachineSet は、gpu-setup.sh が 0 台に戻します)。${RESET}"
fi
if [ "$GPU_ONLY" = us ]; then echo -e "${RED}GPU_ONLY=us のため、ここで終わります${RESET}" >&2; exit 1; fi

echo -e "${BLUE}[2/2] APAC のリージョンを順に試します${RESET}"
if APPLY=1 "$GPU_EC2_CMD" up; then
    echo -e "${GREEN}APAC で確保しました。接続先は、'${GPU_EC2_CMD##*/} status' で確認してください (自動終了: ${ENSURE_HOURS:-4} 時間)${RESET}"
    exit 0
fi
echo -e "${RED}米国でも APAC でも、確保できませんでした。時間を置くか、GPU_TYPES / GPU_REGIONS を変えて、再実行してください${RESET}" >&2
exit 1
