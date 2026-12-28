#!/bin/bash
set -uo pipefail
# =============================================================================
# Script Name: gpu-iam.sh
# Description: AI Agent が、APAC の GPU (EC2) を確保するための、専用の IAM ユーザーを作り、DH の Secret に入れる。
#                plan    作るものを表示する (既定)
#                apply   IAM ユーザーとポリシーを作り、アクセスキーを DH の Secret (aws-gpu-agent) に入れる (APPLY=1)
#                delete  Secret・キー・ポリシー・ユーザーを消す (APPLY=1)
#
# 権限は、必要最小限:
#   - APAC のリージョン (GPU_REGIONS) だけ
#   - 起動 (RunInstances) と、セキュリティグループの作成。終了 (TerminateInstances) と SG の削除は、タグ Project=droneshop-gpu-llm のものだけ
#   - 読み取り (Describe*、AMI の SSM パラメータ、Service Quotas)
# アクセスキーは、画面にもログにも出さない。一時ファイル (0600) を経由して、Secret に入れ、すぐ消す。
#
# 必要なもの: IAM を作れる AWS の認証情報 (AWS_PROFILE)、DH の KUBECONFIG
# =============================================================================
CMD="${1:-plan}"
case "$CMD" in plan|apply|delete) ;; *) echo "使用方法: $0 {plan|apply|delete}   (apply / delete は APPLY=1)"; exit 1 ;; esac
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/colors.sh"
APPLY="${APPLY:-0}"
IAM_USER="${GPU_IAM_USER:-droneshop-gpu-agent}"
POLICY_NAME="droneshop-gpu-llm"
SECRET_NS="${AI_AGENT_NAMESPACE:-ai-agent-platform}"
SECRET_NAME="${GPU_AWS_SECRET:-aws-gpu-agent}"
GPU_REGIONS="${GPU_REGIONS:-ap-northeast-1 ap-northeast-3 ap-northeast-2 ap-south-1 ap-southeast-2 ap-southeast-1 ap-south-2 ap-east-1 ap-east-2 ap-southeast-3 ap-southeast-4 ap-southeast-5 ap-southeast-6 ap-southeast-7}"
TAG="droneshop-gpu-llm"

policy_json() {
    REGIONS="$GPU_REGIONS" TAG="$TAG" python3 - <<'PY'
import json, os
regions = os.environ["REGIONS"].split(); tag = os.environ["TAG"]
rg = {"StringEquals": {"aws:RequestedRegion": regions}}
tagged = {"StringEquals": {"aws:ResourceTag/Project": tag, "aws:RequestedRegion": regions}}
print(json.dumps({"Version": "2012-10-17", "Statement": [
  {"Sid": "ReadOnly", "Effect": "Allow", "Action": ["ec2:Describe*", "service-quotas:GetServiceQuota"], "Resource": "*"},
  {"Sid": "AmiParameter", "Effect": "Allow", "Action": "ssm:GetParameter", "Resource": "arn:aws:ssm:*::parameter/aws/service/deeplearning/*"},
  {"Sid": "Launch", "Effect": "Allow", "Action": ["ec2:RunInstances", "ec2:CreateSecurityGroup", "ec2:AuthorizeSecurityGroupIngress"], "Resource": "*", "Condition": rg},
  {"Sid": "TagOnCreate", "Effect": "Allow", "Action": "ec2:CreateTags", "Resource": "*",
   "Condition": {"StringEquals": {"aws:RequestedRegion": regions, "ec2:CreateAction": ["RunInstances", "CreateSecurityGroup"]}}},
  {"Sid": "OwnOnly", "Effect": "Allow", "Action": ["ec2:TerminateInstances", "ec2:StopInstances", "ec2:DeleteSecurityGroup"], "Resource": "*", "Condition": tagged},
]}))
PY
}

echo "IAM ユーザー: ${IAM_USER} / ポリシー: ${POLICY_NAME} / Secret: ${SECRET_NS}/${SECRET_NAME}"
echo "許可するリージョン: ${GPU_REGIONS}"
echo "許可する操作: 読み取り、起動 (APAC のみ)、終了と SG の削除 (タグ Project=${TAG} のものだけ)"
if [ "$CMD" = plan ] || [ "$APPLY" != 1 ]; then echo "計画の表示だけです。実行するには、APPLY=1 $0 $CMD としてください。"; exit 0; fi

command -v aws >/dev/null 2>&1 || { echo -e "${RED}aws CLI が必要です${RESET}" >&2; exit 1; }
command -v oc >/dev/null 2>&1 || { echo -e "${RED}oc が必要です${RESET}" >&2; exit 1; }
if [ -z "${AWS_PROFILE:-}" ] && [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then
    echo -e "${RED}AWS の認証情報が指定されていません。export AWS_PROFILE=<プロファイル> を設定してください (既定のプロファイルには頼りません)${RESET}" >&2; exit 1
fi
aws sts get-caller-identity --query Account --output text >/dev/null 2>&1 || { echo -e "${RED}AWS に接続できません${RESET}" >&2; exit 1; }

case "$CMD" in
apply)
    if aws iam get-user --user-name "$IAM_USER" >/dev/null 2>&1; then echo "  IAM ユーザーは、あります: $IAM_USER"
    else aws iam create-user --user-name "$IAM_USER" --tags Key=Project,Value="$TAG" >/dev/null || { echo -e "${RED}IAM ユーザーを作れませんでした${RESET}" >&2; exit 1; }
         echo -e "  ${GREEN}作成: $IAM_USER${RESET}"; fi
    aws iam put-user-policy --user-name "$IAM_USER" --policy-name "$POLICY_NAME" --policy-document "$(policy_json)" || { echo -e "${RED}ポリシーを付けられませんでした${RESET}" >&2; exit 1; }
    echo "  ポリシーを付けました: $POLICY_NAME"
    if oc get secret "$SECRET_NAME" -n "$SECRET_NS" >/dev/null 2>&1; then
        echo "  Secret は、あります。キーは、作り直しません (作り直すときは、delete のあとに apply)"; exit 0
    fi
    tmp="$(umask 077; mktemp)"; trap 'command rm -f "$tmp"' EXIT
    out="$(aws iam create-access-key --user-name "$IAM_USER" --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text 2>&1)" || { echo -e "${RED}アクセスキーを作れませんでした (キーは、1 ユーザーに 2 つまで)${RESET}" >&2; exit 1; }
    ( umask 077; printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(printf '%s' "$out" | awk '{print $1}')" "$(printf '%s' "$out" | awk '{print $2}')" > "$tmp" ); out=""
    if oc create secret generic "$SECRET_NAME" -n "$SECRET_NS" --from-env-file="$tmp" >/dev/null; then
        echo -e "  ${GREEN}Secret を作りました: ${SECRET_NS}/${SECRET_NAME} (キーは、表示しません)${RESET}"
    else echo -e "${RED}Secret を作れませんでした。アクセスキーは、残っています。delete で消してください${RESET}" >&2; exit 1; fi
    ;;
delete)
    oc delete secret "$SECRET_NAME" -n "$SECRET_NS" --ignore-not-found >/dev/null 2>&1
    for k in $(aws iam list-access-keys --user-name "$IAM_USER" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null); do
        aws iam delete-access-key --user-name "$IAM_USER" --access-key-id "$k" >/dev/null 2>&1
    done
    aws iam delete-user-policy --user-name "$IAM_USER" --policy-name "$POLICY_NAME" >/dev/null 2>&1 || true
    aws iam delete-user --user-name "$IAM_USER" >/dev/null 2>&1 || true
    echo -e "${GREEN}削除しました (Secret、キー、ポリシー、ユーザー)${RESET}"
    ;;
esac
