#!/usr/bin/env bash
# script/gpu-ec2-vllm.sh を、偽の aws で試す。本物の AWS には接続しない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
cat > "$W/bin/aws" <<'S'
#!/bin/bash
echo "$*" >> "$FAKE_LOG"
case "$*" in
 "sts get-caller-identity"*) echo 111122223333 ;;
 *describe-instance-type-offerings*) r=""; a=""; while [ $# -gt 0 ]; do [ "$1" = --region ] && r="$2"; shift; done
     case "$r" in ap-northeast-1|ap-northeast-3) ;; *) echo "${r}a ${r}c" ;; esac ;;   # 東京と大阪は、提供なし
 *service-quotas*) echo 192.0 ;;
 *describe-vpcs*) case "$*" in
     *ap-east-1*) [ -n "${FAKE_NOVPC:-}" ] && exit 254; echo vpc-1 ;;
     *) if [ -n "${FAKE_NOVPC:-}" ]; then echo None; else echo vpc-1; fi ;; esac ;;
 *create-default-vpc*) echo vpc-new ;;
 *ssm*) echo ami-1 ;;
 *describe-subnets*) echo subnet-1 ;;
 *create-security-group*) echo sg-1 ;;
 *run-instances*) n=$(cat "$FAKE_STATE/n" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$FAKE_STATE/n"
     if [ "$n" -le "${FAKE_FAIL:-2}" ]; then echo "An error occurred (InsufficientInstanceCapacity) when calling RunInstances" >&2; exit 254; fi
     echo i-0abc ;;
 *describe-instances*) echo "running 203.0.113.9" ;;
 *) : ;;
esac
S
chmod +x "$W/bin/aws"
run() { PATH="$W/bin:$PATH" FAKE_LOG="$W/log" FAKE_STATE="$W/state" STATE_DIR="$W/state" AWS_PROFILE=fake "$@" 2>&1; }
S="$ROOT/script/gpu-ec2-vllm.sh"

o="$(env -u AWS_PROFILE -u AWS_ACCESS_KEY_ID PATH="$W/bin:$PATH" STATE_DIR="$W/state" bash "$S" scan 2>&1)"
check "認証情報の指定が無ければ、止まる" grep -q "認証情報が指定されていません" <<<"$o"

o="$(run bash "$S" scan)"
check "scan: 提供の無いリージョンを、そう表示する" grep -q "ap-northeast-1 .*提供なし" <<<"$o"
check "scan: 提供のあるリージョンは、AZ を表示する" grep -q "ap-northeast-2 .*AZ: ap-northeast-2a" <<<"$o"
check "scan は、読み取りだけ (run-instances しない)" bash -c "! grep -q run-instances '$W/log'"

: > "$W/log"; o="$(run bash "$S" up)"
check "up は、APPLY が無ければ、起動しない" bash -c "! grep -q run-instances '$W/log' && grep -q 'APPLY=1' <<<'$o'"

: > "$W/log"; command rm -f "$W/state/n" "$W/state/gpu-llm.env"
run env APPLY=1 FAKE_FAIL=2 bash "$S" up > "$W/out"; o="$(cat "$W/out")"
check "up: 容量不足は、次の AZ・タイプへ進み、起動できたら止まる" bash -c "grep -q '起動しました: i-0abc' '$W/out' && [ \"\$(grep -c run-instances '$W/log')\" = 3 ]"
check "up: 東京・大阪は提供なしで、試さずに進む (最初に試すのは ap-northeast-2)" bash -c "grep -m1 '試します' '$W/out' | grep -q 'ap-northeast-2'"
check "記録ファイルは 0600" bash -c "[ \"\$(stat -f %Lp '$W/state/gpu-llm.env' 2>/dev/null || stat -c %a '$W/state/gpu-llm.env')\" = 600 ]"
check "API キーは、記録ファイルにだけあり、画面には出ない" bash -c "k=\$(sed -n 's/^LLM_API_KEY=//p' '$W/state/gpu-llm.env'); [ -n \"\$k\" ] && ! grep -q \"\$k\" '$W/out'"
check "起動時の設定に、Qwen4 の引数が入る" bash -c "grep -q 'run-instances' '$W/log' && grep -q 'user-data' '$W/log' && grep -q 'qwen4' '$W/log' && grep -q 'tensor-parallel-size=4' '$W/log'"
check "タグ Project=droneshop-gpu-llm を付ける" grep -q "Value=droneshop-gpu-llm" "$W/log"
check "IMDSv2 を必須にする" grep -q "HttpTokens=required" "$W/log"
check "終了時の動作を terminate にする" grep -q "instance-initiated-shutdown-behavior terminate" "$W/log"
check "起動時の設定に、自動終了 (shutdown -h +240) が入る (ENSURE_HOURS=4)" bash -c "grep -q 'shutdown -h +240' '$W/log'"
check "既定のタイプは、米国と同じ (g6e.12xlarge → g6e.24xlarge → p4d.24xlarge)" bash -c "grep -q 'g6e.24xlarge' '$W/log' && grep -q 'g6e.12xlarge' '$W/log'"
check "記録に、自動終了の予定がある" grep -q "^GPU_LLM_STOP_AT=" "$W/state/gpu-llm.env"

o="$(run env APPLY=1 bash "$S" up)"
check "記録ファイルがあれば、二重に起動しない" grep -q "既にあります" <<<"$o"
run bash "$S" status > "$W/out"
check "status: 接続先を表示する (キーの値は出さない)" bash -c "grep -q 'https://203.0.113.9.sslip.io/v1' '$W/out' && ! grep -q \"\$(sed -n 's/^LLM_API_KEY=//p' '$W/state/gpu-llm.env')\" '$W/out'"

: > "$W/log"; o="$(run bash "$S" down)"
check "down は、APPLY が無ければ、消さない" bash -c "! grep -q terminate '$W/log' && [ -f '$W/state/gpu-llm.env' ]"
o="$(run env APPLY=1 bash "$S" down)"
check "down: APPLY=1 で、インスタンスを消し、記録も消す" bash -c "grep -q 'terminate-instances' '$W/log' && [ ! -f '$W/state/gpu-llm.env' ]"

command rm -f "$W/state/n"; o="$(run env APPLY=1 FAKE_FAIL=99 bash "$S" up)"; rc=$?
check "どこでも取れなければ、失敗で終わり、記録を残さない" bash -c "grep -q 'どのリージョン' <<<'$o' && [ ! -f '$W/state/gpu-llm.env' ]"
# prepare
: > "$W/log"; o="$(run env FAKE_NOVPC=1 bash "$S" prepare)"
check "prepare: APPLY が無ければ、作らない" bash -c "! grep -q create-default-vpc '$W/log' && grep -q 'APPLY=1 で作ります' <<<'$o'"
: > "$W/log"; o="$(run env APPLY=1 FAKE_NOVPC=1 GPU_REGIONS='ap-northeast-1 ap-northeast-2 ap-east-1' bash "$S" prepare)"; rc=$?
check "prepare: GPU の提供があり VPC が無いリージョンにだけ作る" bash -c "[ \"\$(grep -c create-default-vpc '$W/log')\" = 1 ] && grep -q 'create-default-vpc --region ap-northeast-2' '$W/log'"
check "prepare: 使えないリージョンは飛ばして、成功で終わる" test "$rc" = 0
: > "$W/log"; o="$(run env APPLY=1 bash "$S" prepare)"
check "prepare: VPC があれば、何も作らない" bash -c "! grep -q create-default-vpc '$W/log'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
