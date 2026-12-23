#!/usr/bin/env bash
# LLM の接続先が無くても、aiagent ステージが deploy とイメージのビルドまで行うことを、dry-run で試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/state"
printf 'SITES="DH"\nSITE_DH_API=https://api.ocp.ddddd.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env -u LLM_API_BASE_URL -u ENABLE_VLLM DRONESHOP_STATE_DIR="$W/state" "$@" "$ROOT/droneshop.sh" up --only aiagent --dry-run --config "$W/c.env" 2>&1; echo "rc=$?"; }
o="$(run env)"
check "接続先が無くても、gemma・deploy・build-agent を実行し、接続先は Gemma にする" bash -c "grep -q 'aiagent.sh setup' <<<'$o' && grep -q 'aiagent.sh gemma' <<<'$o' && grep -q 'aiagent.sh deploy' <<<'$o' && grep -q 'aiagent.sh build-agent' <<<'$o' && grep -q '接続先は Gemma 4 E2B' <<<'$o' && ! grep -q 'aiagent.sh vllm' <<<'$o'"
check "失敗にしない (終了コード 0)" grep -q "rc=0" <<<"$o"
o="$(run env LLM_API_BASE_URL=https://x/v1)"
check "外部 API があっても Gemma は配置する" grep -q "aiagent.sh gemma" <<<"$o"
check "LLM_API_BASE_URL があれば、deploy を実行する" grep -q "aiagent.sh deploy" <<<"$o"
o="$(run env ENABLE_VLLM=1)"
check "ENABLE_VLLM=1 なら、vllm と deploy を実行する" bash -c "grep -q 'aiagent.sh vllm' <<<'$o' && grep -q 'aiagent.sh deploy' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
