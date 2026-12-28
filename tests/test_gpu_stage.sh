#!/usr/bin/env bash
# droneshop.sh の gpu / gpu-down ステージ (Qwen4 の GPU の確保・終了) を、偽の oc / aws / curl で試す。クラスターにも AWS にも触れない。
# 状態の置き場は DRONESHOP_STATE_DIR で一時ディレクトリにする (本物の .droneshop には触れない)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
API="https://api.ocp.ddddd.sandbox1.opentlc.com:6443"
printf 'SITES="DH"\nSITE_DH_API=%s\nSITE_DH_AWS_PROFILE=prof-dh\n' "$API" > "$W/c.env"
cat > "$W/bin/oc" <<S
#!/bin/bash
case "\$*" in "whoami --show-server") echo "$API" ;; whoami) echo fake-user ;; esac
S
cat > "$W/bin/aws" <<'S'
#!/bin/bash
echo "aws $*" >> "$FAKE_LOG"
case "$*" in
 "sts get-caller-identity"*) echo 111122223333 ;;
 *describe-instances*) echo "203.0.113.9" ;;
esac
S
cat > "$W/bin/curl" <<'S'
#!/bin/bash
echo "curl $*" >> "$FAKE_LOG"
printf '%s' "${FAKE_CURL_CODE:-200}"
S
cat > "$W/setup" <<'S'
#!/bin/bash
echo "setup $* types=${GPU_INSTANCE_TYPES:-}" >> "$FAKE_LOG"; [ "$1" = operators ] && exit 0; exit "${FAKE_US_RC:-0}"
S
cat > "$W/ec2" <<'S'
#!/bin/bash
echo "ec2 $* APPLY=${APPLY:-} AWS_PROFILE=${AWS_PROFILE:-}" >> "$FAKE_LOG"
[ "$1" = prepare ] && exit 0
[ "$FAKE_APAC_RC" = 0 ] && printf 'GPU_LLM_REGION=ap-south-1\nGPU_LLM_INSTANCE_ID=i-0abc\nGPU_LLM_SG=sg-1\nLLM_MODEL=qwen4-35b-a3b\nLLM_API_KEY=SECRET-KEY-12345\n' > "$DRONESHOP_STATE_DIR/gpu-llm.env"
exit "${FAKE_APAC_RC:-1}"
S
chmod +x "$W/bin/"* "$W/setup" "$W/ec2"
run() { : > "$W/log"; env PATH="$W/bin:$PATH" FAKE_LOG="$W/log" DRONESHOP_STATE_DIR="$W/state" GPU_SETUP_CMD="$W/setup" GPU_EC2_CMD="$W/ec2" \
    GPU_READY_TIMEOUT=2 GPU_READY_INTERVAL=1 "$@" 2>&1; }
D="$ROOT/droneshop.sh"
has() { grep -q -- "$1" "$W/log"; }

check "up の gpu は、console の次、aiagent の前" bash -c "'$D' stages | sed -n 's/^up: *//p' | grep -q 'console gpu aiagent '"
check "down の gpu-down は、最初 (aiagent-down の前)" bash -c "'$D' stages | sed -n 's/^down: *//p' | grep -q '^gpu-down aiagent-down '"

o="$(run "$D" up --only gpu --dry-run --config "$W/c.env")"
check "ENABLE_GPU が無ければ、飛ばす" grep -q "ENABLE_GPU!=1" <<<"$o"
o="$(run env ENABLE_GPU=1 "$D" up --only gpu --dry-run --config "$W/c.env")"
check "dry-run: gpu-acquire.sh を APPLY=1 と DH のプロファイルで呼ぶと表示する" bash -c "grep -q 'gpu-acquire.sh' <<<'$o' && grep -q 'APPLY=1' <<<'$o' && grep -q 'AWS_PROFILE=prof-dh' <<<'$o'"
o="$(run env ENABLE_GPU=1 LLM_API_BASE_URL=https://x/v1 "$D" up --only gpu --config "$W/c.env")"
check "LLM_API_BASE_URL があれば、確保しない" grep -q "LLM_API_BASE_URL があるため" <<<"$o"

# 米国で取れた
o="$(run env ENABLE_GPU=1 FAKE_US_RC=0 "$D" up --only gpu --config "$W/c.env")"
check "確保の前に、CR の作成と、VPC の準備をする" bash -c "[ \"\$(grep -E '^(setup|ec2)' '$W/log' | awk '{print \$1\" \"\$2}' | tr '\n' ,)\" = 'setup operators,ec2 prepare,setup node,' ]"
check "米国で取れたら、APAC は試さず、案内を出す" bash -c "grep -q '^setup node' '$W/log' && ! grep -q '^ec2 up' '$W/log' && grep -q 'モデル (vllm-qwen4-35b-a3b) の起動' <<<'$o'"
# 米国がだめ → APAC で取れた
command rm -f "$W/state/gpu-llm.env"
run env ENABLE_GPU=1 FAKE_US_RC=1 FAKE_APAC_RC=0 "$D" up --only gpu --config "$W/c.env" > "$W/out"
check "米国がだめなら、APAC (APPLY=1、DH のプロファイル) に進む" bash -c "grep -q '^ec2 up APPLY=1 AWS_PROFILE=prof-dh' '$W/log'"
check "APAC の接続先を取得し、応答を確認して、OK を出す" bash -c "grep -q 'https://203.0.113.9.sslip.io/v1' '$W/out' && grep -q 'Qwen4 が応答しました' '$W/out'"
check "API キーを、画面にも curl の引数にも出さない" bash -c "! grep -q 'SECRET-KEY-12345' '$W/out' && ! grep -q 'SECRET-KEY-12345' '$W/log'"
check "ready の確認は、ヘッダーファイル (@) で、キーを渡す" grep -q -- "-H @" "$W/log"
# 応答しない
run env ENABLE_GPU=1 FAKE_US_RC=1 FAKE_APAC_RC=0 FAKE_CURL_CODE=000 "$D" up --only gpu --config "$W/c.env" > "$W/out"
check "応答しなければ、警告して、続ける (失敗にしない)" grep -q "秒待っても、応答しません" "$W/out"

# 関数 load_gpu_llm_env (aiagent ステージが使う)
{ sed -n '/^gpu_state_env()/p;/^gpu_aws_profile()/p' "$D"; sed -n '/^load_gpu_llm_env() {/,/^}/p' "$D"; } > "$W/fn.sh"
out="$(env PATH="$W/bin:$PATH" FAKE_LOG="$W/log" STATE_DIR="$W/state" SCRIPTS="$ROOT/script" bash -c '
    site_cfg() { echo prof-dh; }
    . "'"$W"'/fn.sh"
    load_gpu_llm_env && echo "$LLM_API_BASE_URL|$LLM_MODEL|${#LLM_API_KEY}"')"
check "load_gpu_llm_env: 接続先・モデル・キー (長さだけ確認) を、環境に設定する" test "$out" = "https://203.0.113.9.sslip.io/v1|qwen4-35b-a3b|16"
out="$(env PATH="$W/bin:$PATH" STATE_DIR="$W/none" SCRIPTS="$ROOT/script" bash -c 'site_cfg() { echo; }; . "'"$W"'/fn.sh"; load_gpu_llm_env && echo set || echo none')"
check "記録が無ければ、何も設定しない" test "$out" = none

# gpu-down
o="$(run "$D" down --only gpu-down --yes --config "$W/c.env")"
check "gpu-down: 記録があれば、gpu-ec2-vllm.sh down を APPLY=1 で呼び、EC2 を終了する" bash -c "grep -q 'terminate-instances' '$W/log' && [ ! -f '$W/state/gpu-llm.env' ]"
o="$(run "$D" down --only gpu-down --yes --config "$W/c.env")"
check "gpu-down: 記録が無ければ、何もしない" bash -c "grep -q '記録がありません' <<<'$o' && ! grep -q terminate '$W/log'"
printf 'GPU_LLM_REGION=r\nGPU_LLM_INSTANCE_ID=i-1\nLLM_API_KEY=k\n' > "$W/state/gpu-llm.env"
printf 'SITES="DH"\nSITE_DH_API=%s\n' "$API" > "$W/c2.env"
o="$(run env -u AWS_PROFILE -u AWS_ACCESS_KEY_ID "$D" down --only gpu-down --yes --config "$W/c2.env")"
check "gpu-down: AWS の認証情報が無ければ、課金が続くと警告する" bash -c "grep -q '課金が続きます' <<<'$o' && ! grep -q terminate '$W/log'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
