#!/usr/bin/env bash
# droneshop.sh init の「LLM の接続先」の質問を、偽の oc で試す。クラスターにも AWS にも触れない。DRONESHOP_STATE_DIR は一時ディレクトリ。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
printf '#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; esac\n' > "$W/bin/oc"; chmod +x "$W/bin/oc"
API="https://api.ocp.aaaaa.sandbox1.opentlc.com:6443"
KEY="SECRET-LLM-KEY-777"
# 入力: A の URL、認証 1 (ブラウザ)、B・C・DH・F は空、ディスクサイズ空、そのあと LLM の質問 ($1...)
run() { local cfg="$1"; shift; { printf '%s\n1\n\n\n\n\n\n' "$API"; printf '%s\n' "$@"; } | env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" init --config "$cfg" 2>&1; }

o="$(run "$W/g.env" 1 6)"
check "1 (GPU): ENABLE_GPU=1 と ENSURE_HOURS を clusters.env に書く" bash -c "grep -q '^ENABLE_GPU=1' '$W/g.env' && grep -q '^ENSURE_HOURS=6' '$W/g.env'"
check "1 (GPU): DH の AWS プロファイルが無ければ、APAC は使えないと警告" grep -q "APAC の EC2 は使えません" <<<"$o"

o="$(run "$W/e.env" 2 https://llm.example/v1 my-model "$KEY")"
check "2 (外部): URL とモデルを clusters.env に書く" bash -c "grep -q '^LLM_API_BASE_URL=https://llm.example/v1' '$W/e.env' && grep -q '^LLM_MODEL=my-model' '$W/e.env'"
check "2 (外部): キーは、secrets.env (0600) に保存し、clusters.env には書かない" bash -c "grep -q '^LLM_API_KEY=$KEY' '$W/state/secrets.env' && ! grep -q '$KEY' '$W/e.env' && [ \"\$(stat -f %Lp '$W/state/secrets.env' 2>/dev/null || stat -c %a '$W/state/secrets.env')\" = 600 ]"
check "2 (外部): キーを画面に出さない" bash -c "! grep -q '$KEY' <<<'$o'"
check "2 (外部): ENABLE_GPU は、書かない" bash -c "! grep -q '^ENABLE_GPU' '$W/e.env'"

# 再実行で、2 → 1 に切り替えると、古い接続先を消す。3 (後で) なら、そのまま残す
o="$(run "$W/e.env" 3)"
check "3 (後で): 既存の LLM の設定を、残す" grep -q '^LLM_API_BASE_URL=https://llm.example/v1' "$W/e.env"
o="$(run "$W/e.env" 1 4)"
check "2 → 1: 古い LLM_API_BASE_URL を消す" bash -c "! grep -q '^LLM_API_BASE_URL' '$W/e.env' && grep -q '^ENABLE_GPU=1' '$W/e.env'"
printf 'ENABLE_AIAGENT=0\n' > "$W/n.env"; o="$(run "$W/n.env" 3)"
check "ENABLE_AIAGENT=0 なら、LLM の質問を出さない (質問を出す対照: 上の実行は出す)" bash -c "! grep -q 'LLM の接続先' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
