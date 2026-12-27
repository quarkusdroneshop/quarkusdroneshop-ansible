#!/usr/bin/env bash
# droneshop.sh verify (起動確認): Deployment の準備・Route の応答・停止中・未ログイン・記録ファイルを、偽の oc / curl で試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
case "$*" in
  "whoami --show-server") echo "https://api.ocp.aaaaa.sandbox1.opentlc.com:6443" ;;
  whoami) [ "${FAKE_LOGGED_OUT:-}" = 1 ] && exit 1; echo u ;;
  *"get applications.argoproj.io"*) cat <<'J'
{"items":[{"metadata":{"name":"app-ok"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}},
 {"metadata":{"name":"app-drift"},"status":{"sync":{"status":"OutOfSync"},"health":{"status":"Healthy"},"resources":[{"kind":"Deployment","name":"counter","status":"OutOfSync"}]}},
 {"metadata":{"name":"app-prune"},"status":{"sync":{"status":"OutOfSync"},"health":{"status":"Healthy"},"resources":[{"kind":"ConfigMap","name":"old","status":"OutOfSync","requiresPruning":true}]}},
 {"metadata":{"name":"app-unknown"},"status":{"sync":{"status":"Unknown"},"health":{"status":"Healthy"},"conditions":[{"type":"ComparisonError","message":"unable to resolve parseableType"}]}}]}
J
  ;;
  *"get deploy"*) printf 'web 2 2\ncounter 2 1\nold 0 \n' ;;
  *"get route"*) printf 'web web.example.test\nbad bad.example.test\n' ;;
esac
S
cat > "$W/bin/curl" <<'S'
#!/bin/bash
case "$*" in *bad.example.test*) printf 503 ;; *) printf 302 ;; esac
S
chmod +x "$W/bin/"*
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" DATAPRODUCTS_DIR="$W/no-dataproducts" NO_COLOR=1 "$@" "$ROOT/droneshop.sh" verify --config "$W/c.env" 2>&1; echo "rc=$?"; }
o="$(run env)"
check "準備できた Deployment は OK" grep -q "✓ quarkusdroneshop-demo/web: 2/2" <<<"$o"
check "足りない Deployment は NG (1/2)" grep -q "✗ quarkusdroneshop-demo/counter: 1/2" <<<"$o"
check "replicas=0 は、停止中" grep -q "old: 停止中" <<<"$o"
check "Route: 302 は応答あり" grep -q "✓ route quarkusdroneshop-demo/web: HTTP 302" <<<"$o"
check "Route: 503 は NG" grep -q "✗ route quarkusdroneshop-demo/bad: HTTP 503" <<<"$o"
check "NG があれば、終了コード 1" grep -q "rc=1" <<<"$o"
check "要約に NG の件数 (4 件) を出す" grep -q "NG が 4 件" <<<"$o"
check "Argo CD: OutOfSync は NG" grep -q "✗ Argo CD app-drift: OutOfSync Deployment/counter" <<<"$o"
check "Argo CD: 削除待ちだけなら OK" grep -q "✓ Argo CD app-prune" <<<"$o"
check "Argo CD: 比較できないときは NG と直し方" grep -q "✗ Argo CD app-unknown: .*再起動で直ります" <<<"$o"
f="$(ls "$W/state/logs"/*.verify | head -1)"
check "記録: @@VERIFY の形式" grep -Eq '^@@VERIFY [0-9]+ A deploy quarkusdroneshop-demo/web ok 2/2$' "$f"
check "記録: route の ng" grep -q " A route quarkusdroneshop-demo/bad ng HTTP-503" "$f"
o="$(run env FAKE_LOGGED_OUT=1)"
check "未ログインなら、ログインを促して、失敗で終わる" bash -c "grep -q 'ログインできません' <<<'$o' && grep -q 'rc=1' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
