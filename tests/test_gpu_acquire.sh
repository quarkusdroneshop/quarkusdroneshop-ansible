#!/usr/bin/env bash
# script/gpu-acquire.sh (米国 → APAC の順で確保) と script/gpu-iam.sh を、偽のコマンドで試す。本物の AWS / クラスターには触れない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
cat > "$W/setup" <<'S'
#!/bin/bash
echo "setup $* types=$GPU_INSTANCE_TYPES expected=$GPU_EXPECTED" >> "$FAKE_LOG"; exit "${FAKE_US_RC:-0}"
S
cat > "$W/ec2" <<'S'
#!/bin/bash
echo "ec2 $* APPLY=${APPLY:-}" >> "$FAKE_LOG"; exit "${FAKE_APAC_RC:-0}"
S
chmod +x "$W/setup" "$W/ec2"
A="$ROOT/script/gpu-acquire.sh"
run() { : > "$W/log"; env FAKE_LOG="$W/log" GPU_SETUP_CMD="$W/setup" GPU_EC2_CMD="$W/ec2" "$@" 2>&1; }

o="$(run bash "$A")"
check "APPLY が無ければ、何も実行しない" bash -c "[ ! -s '$W/log' ]"
o="$(run env APPLY=1 FAKE_US_RC=0 bash "$A")"
check "米国で取れたら、APAC は試さない" bash -c "grep -q '^setup node' '$W/log' && ! grep -q '^ec2' '$W/log'"
check "米国は、GPU 4 枚・既定の候補 (g6e.12xlarge g6e.24xlarge p4d.24xlarge) で試す" grep -q "types=g6e.12xlarge g6e.24xlarge p4d.24xlarge expected=4" "$W/log"
o="$(run env APPLY=1 FAKE_US_RC=1 FAKE_APAC_RC=0 bash "$A")"; rc=$?
check "米国がだめなら、APAC (up、APPLY=1) に進む" bash -c "grep -q '^setup node' '$W/log' && grep -q '^ec2 up APPLY=1' '$W/log'"
o="$(run env APPLY=1 FAKE_US_RC=1 FAKE_APAC_RC=1 bash "$A")"; rc=$?
check "両方だめなら、失敗で終わる" bash -c "[ $rc != 0 ] && grep -q '確保できませんでした' <<<\"\$(cat <<'X'
$o
X
)\""
o="$(run env APPLY=1 GPU_ONLY=apac bash "$A")"
check "GPU_ONLY=apac は、米国を試さない" bash -c "! grep -q '^setup' '$W/log' && grep -q '^ec2 up' '$W/log'"
o="$(run env APPLY=1 GPU_ONLY=us FAKE_US_RC=1 bash "$A")"
check "GPU_ONLY=us で米国がだめなら、APAC に進まず、失敗" bash -c "! grep -q '^ec2' '$W/log'"
o="$(run env APPLY=1 GPU_TYPES='p4d.24xlarge' bash "$A")"
check "GPU_TYPES で、候補を変えられる" grep -q "types=p4d.24xlarge" "$W/log"

# --- gpu-iam.sh ---
mkdir "$W/bin"
cat > "$W/bin/aws" <<'S'
#!/bin/bash
echo "aws $*" >> "$FAKE_LOG"
case "$*" in
 "sts get-caller-identity"*) echo 111122223333 ;;
 "iam get-user"*) [ -f "$FAKE_STATE/user" ] && echo '{}' || exit 255 ;;
 "iam create-user"*) touch "$FAKE_STATE/user" ;;
 "iam create-access-key"*) printf 'AKIAFAKEKEY0001\tFAKESECRET-abc-123\n' ;;
 "iam list-access-keys"*) echo AKIAFAKEKEY0001 ;;
esac
S
cat > "$W/bin/oc" <<'S'
#!/bin/bash
echo "oc $*" >> "$FAKE_LOG"
case "$*" in
 "get secret"*) [ -f "$FAKE_STATE/secret" ] && exit 0 || exit 1 ;;
 "create secret"*) for a in "$@"; do case "$a" in --from-env-file=*) cp "${a#--from-env-file=}" "$FAKE_STATE/secret.env" ;; esac; done; touch "$FAKE_STATE/secret" ;;
esac
S
chmod +x "$W/bin/aws" "$W/bin/oc"; mkdir "$W/state"
I="$ROOT/script/gpu-iam.sh"
irun() { env PATH="$W/bin:$PATH" FAKE_LOG="$W/log" FAKE_STATE="$W/state" AWS_PROFILE=fake "$@" 2>&1; }

: > "$W/log"; o="$(irun bash "$I" plan)"
check "iam plan: 何も作らない (aws / oc を呼ばない)" bash -c "[ ! -s '$W/log' ]"
: > "$W/log"; o="$(irun bash "$I" apply)"
check "iam apply: APPLY が無ければ、何も作らない" bash -c "[ ! -s '$W/log' ]"
: > "$W/log"; o="$(env -u AWS_PROFILE PATH="$W/bin:$PATH" FAKE_LOG="$W/log" FAKE_STATE="$W/state" APPLY=1 bash "$I" apply 2>&1)"
check "iam apply: AWS の認証情報の指定が無ければ、止まる" grep -q "認証情報が指定されていません" <<<"$o"
: > "$W/log"; o="$(irun env APPLY=1 bash "$I" apply)"
check "iam apply: ユーザー・ポリシー・キー・Secret を作る" bash -c "grep -q 'iam create-user' '$W/log' && grep -q 'iam put-user-policy' '$W/log' && grep -q 'iam create-access-key' '$W/log' && grep -q 'oc create secret generic aws-gpu-agent -n ai-agent-platform' '$W/log'"
check "ポリシーは、APAC のリージョンとタグに絞る" bash -c "grep 'put-user-policy' '$W/log' | grep -q 'ap-northeast-1' && grep 'put-user-policy' '$W/log' | grep -q 'droneshop-gpu-llm' && ! grep 'put-user-policy' '$W/log' | grep -q 'us-east'"
check "アクセスキーを、画面にもログにも出さない" bash -c "! grep -q 'FAKESECRET' <<<'$o' && ! grep -q 'FAKESECRET' '$W/log' && ! grep -q 'FAKESECRET' <<<\"\$(grep '^oc ' '$W/log')\""
check "Secret には、キーが入る (一時ファイル経由)" grep -q "AWS_SECRET_ACCESS_KEY=FAKESECRET-abc-123" "$W/state/secret.env"
: > "$W/log"; o="$(irun env APPLY=1 bash "$I" apply)"
check "iam apply: Secret があれば、キーを作り直さない" bash -c "! grep -q 'create-access-key' '$W/log'"
: > "$W/log"; o="$(irun env APPLY=1 bash "$I" delete)"
check "iam delete: Secret・キー・ポリシー・ユーザーを消す" bash -c "grep -q 'oc delete secret aws-gpu-agent' '$W/log' && grep -q 'delete-access-key' '$W/log' && grep -q 'delete-user-policy' '$W/log' && grep -q 'iam delete-user ' '$W/log'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
