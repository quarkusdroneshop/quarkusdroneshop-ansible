#!/bin/bash
set -uo pipefail
# =============================================================================
# Script Name: gpu-ec2-vllm.sh
# Description: OpenShift の外 (単体の EC2 GPU インスタンス) で、Qwen4 を vLLM で動かす。
#              米国のリージョンで GPU が取れないときに、APAC のリージョンを順に見て、空いているところで起動する。
#                0. prepare 既定の VPC が無いリージョンに作る (APPLY=1 で作成。新しい AWS アカウントでは、up の前に要る)
#                1. scan   各リージョン・インスタンスタイプで、提供される AZ と、vCPU の上限を表示する (読み取りだけ)
#                2. up     リージョン → インスタンスタイプ → AZ の順に、実際に起動を試す。容量不足なら、次へ進む
#                          起動できたら、vLLM (Qwen4) と、TLS つきのプロキシ (Caddy) を、起動時の初期化で立てる
#                3. status 起動したインスタンスの状態と、LLM の接続先 (.droneshop/gpu-llm.env) を表示する
#                4. down   インスタンスとセキュリティグループを消す (課金を止める)
#
# 安全のため:
#   - 既定は、計画の表示だけ (up は APPLY=1 で、はじめて起動する)。GPU は、1 時間に数ドルから数十ドルかかる
#   - AWS の認証情報は、明示したものだけ (AWS_PROFILE か、AWS_ACCESS_KEY_ID)。既定のプロファイルには頼らない
#   - 作るもの (インスタンス・セキュリティグループ) には、タグ Project=droneshop-gpu-llm を付け、down は、そのタグのものだけを消す
#   - API キーは、スクリプトが作り、画面には出さず、.droneshop/gpu-llm.env (0600) にだけ書く
#
# Usage:
#   export AWS_PROFILE=droneshop-dhsite
#   APPLY=1 ./script/gpu-ec2-vllm.sh prepare
#   ./script/gpu-ec2-vllm.sh scan
#   APPLY=1 ./script/gpu-ec2-vllm.sh up
#   ./script/gpu-ec2-vllm.sh status
#   APPLY=1 ./script/gpu-ec2-vllm.sh down
#
#   GPU_REGIONS   見るリージョンの順番 (既定: ap-northeast-1 ap-northeast-3 ap-northeast-2 ap-south-1 ap-southeast-2 ap-southeast-1 ap-south-2 ap-east-1 ap-east-2 ap-southeast-3 ap-southeast-4 ap-southeast-5 ap-southeast-6 ap-southeast-7)
#   GPU_TYPES     インスタンスタイプの順番 (既定: g6e.12xlarge g6e.24xlarge p4d.24xlarge。米国のクラスターの GPU_TARGETS と同じ順)
#   ENSURE_HOURS  この時間で、インスタンスが自動的に終了する (既定 4。米国側の ENSURE_HOURS と同じ考え方)
#   VLLM_TP       tensor-parallel-size (既定: タイプ別。g6e.12xlarge=4, p5.48xlarge=8)
#   ALLOW_CIDR    443/80 を開ける接続元 (既定 0.0.0.0/0。Let's Encrypt の確認に、80 が要る。API キーで守る)
#   ROOT_GB       ルートボリュームの GiB (既定 300。モデル約 60GB + イメージ)
#   AMI_ID        AMI を直接指定 (既定: リージョンごとに、Deep Learning Base (NVIDIA ドライバ入り) を SSM から取得)
# =============================================================================

CMD="${1:-}"
case "$CMD" in prepare|scan|up|status|url|down) ;; *) echo "使用方法: $0 {prepare|scan|up|status|url|down}   (prepare / up / down は APPLY=1 で実行。url は、接続先の URL だけを出す)"; exit 1 ;; esac
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_DIR="${STATE_DIR:-$ROOT_DIR/.droneshop}"
OUT_ENV="$STATE_DIR/gpu-llm.env"
TAG="droneshop-gpu-llm"
APPLY="${APPLY:-0}"
GPU_REGIONS="${GPU_REGIONS:-ap-northeast-1 ap-northeast-3 ap-northeast-2 ap-south-1 ap-southeast-2 ap-southeast-1 ap-south-2 ap-east-1 ap-east-2 ap-southeast-3 ap-southeast-4 ap-southeast-5 ap-southeast-6 ap-southeast-7}"
GPU_TYPES="${GPU_TYPES:-g6e.12xlarge g6e.24xlarge p4d.24xlarge}"   # 米国の GPU_TARGETS (MachineSet) と同じ順
ENSURE_HOURS="${ENSURE_HOURS:-4}"                                      # この時間で、インスタンスが自分で終了する (課金を残さない)
ALLOW_CIDR="${ALLOW_CIDR:-0.0.0.0/0}"
ROOT_GB="${ROOT_GB:-300}"
MODEL_REPO="${MODEL_REPO:-Qwen/Qwen4-35B-A3B-FP8}"
SERVED_NAME="${SERVED_NAME:-qwen4-35b-a3b}"
VLLM_IMAGE="${VLLM_IMAGE:-docker.io/vllm/vllm-openai:qwen4}"

command -v aws >/dev/null 2>&1 || { echo -e "${RED}エラー: aws CLI が必要です${RESET}" >&2; exit 1; }
if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
    echo -e "${RED}エラー: AWS の認証情報が指定されていません。export AWS_PROFILE=<プロファイル> を設定してください (既定のプロファイルには頼りません)${RESET}" >&2; exit 1
fi
ACCOUNT="$(aws sts get-caller-identity --query Account --output text 2>&1)" || { echo -e "${RED}エラー: AWS に接続できません: ${ACCOUNT}${RESET}" >&2; exit 1; }
echo "AWS アカウント: ${ACCOUNT}"

tp_for() { case "${VLLM_TP:-}" in '') ;; *) echo "$VLLM_TP"; return ;; esac
    case "$1" in g6e.12xlarge|g6e.24xlarge) echo 4 ;; g6e.48xlarge|p5.48xlarge|p4d.24xlarge) echo 8 ;; *) echo 4 ;; esac; }
vcpu_for() { case "$1" in g6e.12xlarge) echo 48 ;; g6e.24xlarge) echo 96 ;; g6e.48xlarge) echo 192 ;; p4d.24xlarge) echo 96 ;; p5.48xlarge) echo 192 ;; *) echo 0 ;; esac; }
quota_code_for() { case "$1" in g*) echo L-DB2E81BA ;; p*) echo L-417A185B ;; *) echo "" ;; esac; }   # G と VT / P の、オンデマンドの vCPU の上限

# リージョン $1 で、タイプ $2 を提供する AZ (空白区切り)
azs_for() { aws ec2 describe-instance-type-offerings --region "$1" --location-type availability-zone \
    --filters "Name=instance-type,Values=$2" --query 'InstanceTypeOfferings[].Location' --output text 2>/dev/null | tr '\t' ' '; }
quota_of() { local c; c="$(quota_code_for "$2")"; [ -n "$c" ] || return 0
    aws service-quotas get-service-quota --region "$1" --service-code ec2 --quota-code "$c" --query 'Quota.Value' --output text 2>/dev/null | cut -d. -f1; }

scan() {
    local r t azs q need
    echo "--- APAC のリージョンを順に見ます (提供される AZ と vCPU の上限。実際の空きは、up で起動して初めて分かります)"
    for r in $GPU_REGIONS; do
        for t in $GPU_TYPES; do
            azs="$(azs_for "$r" "$t")"; q="$(quota_of "$r" "$t")"; need="$(vcpu_for "$t")"
            if [ -z "$azs" ]; then printf '  %-16s %-14s 提供なし (このリージョンでは、使えません)\n' "$r" "$t"; continue; fi
            if [ -n "$q" ] && [ "$q" -lt "$need" ] 2>/dev/null; then
                printf '  %-16s %-14s AZ: %s  vCPU 上限 %s < 必要 %s  (上限の引き上げの申請が要ります)\n' "$r" "$t" "$azs" "$q" "$need"
            else
                printf '  %-16s %-14s AZ: %s  vCPU 上限 %s (必要 %s)\n' "$r" "$t" "$azs" "${q:-不明}" "$need"
            fi
        done
    done
}

# 既定の VPC が無いと、up はそのリージョンを飛ばす。対象の GPU を提供するリージョンにだけ作る (何度実行してもよい)
prepare() {
    local r t vpc offered failed=0
    for r in $GPU_REGIONS; do
        if ! vpc="$(aws ec2 describe-vpcs --region "$r" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text 2>/dev/null)"; then
            echo "  $r: 使えないため、飛ばします (アカウントで有効化していないか、権限がありません)"; continue
        fi
        case "$vpc" in vpc-*) echo "  $r: 既定の VPC があります"; continue ;; esac
        offered=""
        for t in $GPU_TYPES; do [ -z "$(azs_for "$r" "$t")" ] || { offered=1; break; }; done
        [ -n "$offered" ] || { echo "  $r: 対象の GPU の提供が無いため、作りません"; continue; }
        if [ "$APPLY" != 1 ]; then echo "  $r: 既定の VPC がありません (APPLY=1 で作ります)"; continue; fi
        if vpc="$(aws ec2 create-default-vpc --region "$r" --query 'Vpc.VpcId' --output text 2>&1)"; then
            echo -e "${GREEN}  $r: 既定の VPC を作りました (${vpc})${RESET}"
        else
            echo -e "${RED}  $r: 既定の VPC を作れませんでした: ${vpc}${RESET}" >&2; failed=1
        fi
    done
    return "$failed"
}

user_data() { # tp api_key
cat <<EOF
#!/bin/bash
set -eux
exec > /var/log/gpu-llm-init.log 2>&1
shutdown -h +$((ENSURE_HOURS*60)) 'droneshop gpu-llm: 自動終了'
if ! command -v docker >/dev/null 2>&1; then
  apt-get update -y && apt-get install -y docker.io
fi
if ! docker info 2>/dev/null | grep -qi nvidia; then
  distribution=\$(. /etc/os-release; echo \$ID\$VERSION_ID)
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg || true
  curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' > /etc/apt/sources.list.d/nvidia-container-toolkit.list || true
  apt-get update -y && apt-get install -y nvidia-container-toolkit && nvidia-ctk runtime configure --runtime=docker && systemctl restart docker
fi
mkdir -p /opt/models && cd /opt/models
docker run --rm -v /opt/models:/mnt/models python:3.11-slim sh -c "pip install -q huggingface_hub && python3 -c \"from huggingface_hub import snapshot_download; snapshot_download(repo_id='${MODEL_REPO}', local_dir='/mnt/models/${SERVED_NAME}')\""
docker run -d --name vllm --restart unless-stopped --gpus all --ipc=host -p 127.0.0.1:8000:8000 -v /opt/models:/mnt/models ${VLLM_IMAGE} \\
  /mnt/models/${SERVED_NAME} --served-model-name=${SERVED_NAME} --trust-remote-code --enable-prefix-caching \\
  --tensor-parallel-size=$1 --max-model-len=65536 --disable-flashinfer-autotune \\
  --enable-auto-tool-choice --tool-call-parser=qwen4 --reasoning-parser=qwen4 --api-key=$2 --port=8000
TOKEN=\$(curl -s -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')
IP=\$(curl -s -H "X-aws-ec2-metadata-token: \$TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4)
mkdir -p /opt/caddy
printf '%s.sslip.io {\\n  reverse_proxy 127.0.0.1:8000\\n}\\n' "\$IP" > /opt/caddy/Caddyfile
docker run -d --name caddy --restart unless-stopped --network host -v /opt/caddy:/etc/caddy -v caddy_data:/data caddy:2
EOF
}

up() {
    local r t az tp key subnet ami vpc sg iid ud
    [ "$APPLY" = 1 ] || { scan; echo; echo "計画の表示だけです。起動するには、APPLY=1 を付けてください (GPU の課金が始まります)。"; return 0; }
    command -v openssl >/dev/null 2>&1 || { echo -e "${RED}エラー: openssl が必要です (API キーを作るため)${RESET}" >&2; return 1; }
    if [ -f "$OUT_ENV" ]; then echo -e "${RED}エラー: $OUT_ENV が既にあります。先に status で確認し、不要なら down で消してください${RESET}" >&2; return 1; fi
    key="$(openssl rand -hex 24)"
    for r in $GPU_REGIONS; do
        vpc="$(aws ec2 describe-vpcs --region "$r" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text 2>/dev/null)"
        case "$vpc" in vpc-*) ;; *) echo -e "${YELLOW}  $r: 既定の VPC が無いため、飛ばします (作るには: APPLY=1 $0 prepare)${RESET}"; continue ;; esac
        ami="${AMI_ID:-$(aws ssm get-parameter --region "$r" --name /aws/service/deeplearning/ami/x86_64/base-oss-nvidia-driver-gpu-ubuntu-22.04/latest/ami-id --query 'Parameter.Value' --output text 2>/dev/null)}"
        case "$ami" in ami-*) ;; *) echo -e "${YELLOW}  $r: AMI を取得できないため、飛ばします (AMI_ID= で指定できます)${RESET}"; continue ;; esac
        sg=""
        for t in $GPU_TYPES; do
            tp="$(tp_for "$t")"
            for az in $(azs_for "$r" "$t"); do
                subnet="$(aws ec2 describe-subnets --region "$r" --filters "Name=availability-zone,Values=$az" Name=default-for-az,Values=true --query 'Subnets[0].SubnetId' --output text 2>/dev/null)"
                case "$subnet" in subnet-*) ;; *) continue ;; esac
                if [ -z "$sg" ]; then
                    sg="$(aws ec2 create-security-group --region "$r" --group-name "$TAG" --description "$TAG" --vpc-id "$vpc" \
                        --tag-specifications "ResourceType=security-group,Tags=[{Key=Project,Value=$TAG}]" --query GroupId --output text 2>/dev/null)"
                    [ -n "$sg" ] || sg="$(aws ec2 describe-security-groups --region "$r" --filters "Name=group-name,Values=$TAG" "Name=vpc-id,Values=$vpc" --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)"
                    aws ec2 authorize-security-group-ingress --region "$r" --group-id "$sg" --ip-permissions \
                        "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=$ALLOW_CIDR}]" "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=$ALLOW_CIDR}]" >/dev/null 2>&1 || true
                fi
                echo -e "${BLUE}  試します: $r / $az / $t${RESET}"
                ud="$(user_data "$tp" "$key")"
                if iid="$(aws ec2 run-instances --region "$r" --image-id "$ami" --instance-type "$t" --subnet-id "$subnet" --security-group-ids "$sg" \
                    --associate-public-ip-address --metadata-options HttpTokens=required --instance-initiated-shutdown-behavior terminate \
                    --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=$ROOT_GB,VolumeType=gp3,DeleteOnTermination=true}" \
                    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$TAG},{Key=Project,Value=$TAG}]" \
                    --user-data "$ud" --query 'Instances[0].InstanceId' --output text 2>"$STATE_DIR/.gpu-run.err")"; then
                    echo -e "${GREEN}  起動しました: $iid ($r / $az / $t)${RESET}"
                    mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
                    ( umask 077; { echo "GPU_LLM_REGION=$r"; echo "GPU_LLM_INSTANCE_ID=$iid"; echo "GPU_LLM_SG=$sg"; echo "LLM_MODEL=$SERVED_NAME"
                                   echo "GPU_LLM_STOP_AT=$(date -u -v+${ENSURE_HOURS}H +%FT%TZ 2>/dev/null || date -u -d "+${ENSURE_HOURS} hours" +%FT%TZ)"; echo "LLM_API_KEY=$key"; echo "# LLM_API_BASE_URL は、公開 IP が決まってから (status で表示): https://<IP>.sslip.io/v1"; } > "$OUT_ENV" )
                    echo "  モデルのダウンロードと起動に、数十分かかります。接続先は './script/gpu-ec2-vllm.sh status' で確認してください。"
                    return 0
                fi
                if grep -qE 'InsufficientInstanceCapacity|Unsupported|VcpuLimitExceeded|MaxSpotInstanceCountExceeded' "$STATE_DIR/.gpu-run.err" 2>/dev/null; then
                    echo -e "${YELLOW}    空きなし/使えません: $(grep -oE 'InsufficientInstanceCapacity|Unsupported|VcpuLimitExceeded' "$STATE_DIR/.gpu-run.err" | head -1) → 次へ${RESET}"
                else
                    echo -e "${RED}    起動に失敗しました (次へ進みます): $(head -c 200 "$STATE_DIR/.gpu-run.err" 2>/dev/null)${RESET}"
                fi
            done
        done
        # このリージョンでは取れなかった: 作ったセキュリティグループは、消す
        [ -n "$sg" ] && aws ec2 delete-security-group --region "$r" --group-id "$sg" >/dev/null 2>&1 || true
    done
    echo -e "${RED}どのリージョン・タイプ・AZ でも、起動できませんでした。GPU_REGIONS / GPU_TYPES を変えるか、時間を置いて再実行してください${RESET}" >&2
    return 1
}

load_out() { [ -f "$OUT_ENV" ] || { echo "起動したインスタンスの記録 ($OUT_ENV) がありません"; return 1; }
    GPU_LLM_REGION="$(sed -n 's/^GPU_LLM_REGION=//p' "$OUT_ENV")"; GPU_LLM_INSTANCE_ID="$(sed -n 's/^GPU_LLM_INSTANCE_ID=//p' "$OUT_ENV")"; GPU_LLM_SG="$(sed -n 's/^GPU_LLM_SG=//p' "$OUT_ENV")"; }

status() {
    load_out || return 1
    local st ip
    st="$(aws ec2 describe-instances --region "$GPU_LLM_REGION" --instance-ids "$GPU_LLM_INSTANCE_ID" --query 'Reservations[0].Instances[0].[State.Name,PublicIpAddress]' --output text 2>&1)"
    echo "インスタンス: $GPU_LLM_INSTANCE_ID ($GPU_LLM_REGION)  状態/IP: $st"
    ip="$(printf '%s' "$st" | awk '{print $2}')"
    if [ -n "$ip" ] && [ "$ip" != None ]; then
        echo "自動終了の予定 (UTC): $(sed -n 's/^GPU_LLM_STOP_AT=//p' "$OUT_ENV")"
        echo "LLM_API_BASE_URL=https://${ip}.sslip.io/v1   (LLM_MODEL=${SERVED_NAME}。LLM_API_KEY は $OUT_ENV にあります。値は表示しません)"
    fi
}

# 接続先の URL だけを出す (キーは出さない)。公開 IP がまだ無ければ、失敗で返る
url() {
    load_out || return 1
    local ip
    ip="$(aws ec2 describe-instances --region "$GPU_LLM_REGION" --instance-ids "$GPU_LLM_INSTANCE_ID" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text 2>/dev/null)"
    case "$ip" in ''|None|null) return 1 ;; esac
    echo "https://${ip}.sslip.io/v1"
}

down() {
    load_out || return 1
    echo "削除するもの: インスタンス $GPU_LLM_INSTANCE_ID ($GPU_LLM_REGION) とセキュリティグループ ${GPU_LLM_SG:-なし}"
    [ "$APPLY" = 1 ] || { echo "計画の表示だけです。実行するには、APPLY=1 を付けてください。"; return 0; }
    aws ec2 terminate-instances --region "$GPU_LLM_REGION" --instance-ids "$GPU_LLM_INSTANCE_ID" >/dev/null && \
    aws ec2 wait instance-terminated --region "$GPU_LLM_REGION" --instance-ids "$GPU_LLM_INSTANCE_ID"
    [ -n "$GPU_LLM_SG" ] && aws ec2 delete-security-group --region "$GPU_LLM_REGION" --group-id "$GPU_LLM_SG" >/dev/null 2>&1 || true
    command rm -f "$OUT_ENV"
    echo -e "${GREEN}削除しました${RESET}"
}

mkdir -p "$STATE_DIR"
"$CMD"
