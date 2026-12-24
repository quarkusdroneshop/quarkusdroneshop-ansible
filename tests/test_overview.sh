#!/usr/bin/env bash
# overview / preflight: 偽の oc と curl で、接続中・未ログイン・NG の表示と、preflight の exit code を試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
cat > "$W/bin/oc" <<'S'
#!/bin/bash
# KUBECONFIG の名前に A を含むものだけログイン済みにする。FAKE_SC=none で、既定の StorageClass なし
case "$*" in
  "whoami --show-server") case "$KUBECONFIG" in *kubeconfig-A) echo https://api.ocp.aaaaa.sandbox1.opentlc.com:6443;; *) echo https://api.ocp.bbbbb.sandbox1.opentlc.com:6443;; esac ;;
  whoami) case "$KUBECONFIG" in *kubeconfig-A) echo admin;; *) exit 1;; esac ;;
  "get clusterversion"*) echo 4.21.46 ;;
  "auth can-i"*) echo yes ;;
  "get storageclass"*) [ "$FAKE_SC" = none ] || echo gp3-csi ;;
  "get csv"*) ;;
  "get nodes"*) echo "n1 Ready" ;;
  "get deploy"*) printf 'a 1/1 1 1 1d\nb 0/1 0 0 1d\n' ;;
esac
S
printf '#!/bin/bash\nexit 0\n' > "$W/bin/curl"; chmod +x "$W/bin/"*
printf 'SITES="A B"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\n' > "$W/c.env"
run() { env PATH="$W/bin:$PATH" DRONESHOP_STATE_DIR="$W/state" NO_COLOR=1 "$@" 2>&1 </dev/null; echo "rc=$?"; }
D="$ROOT/droneshop.sh"; mkdir -p "$W/state"; touch "$W/state/kubeconfig-A" "$W/state/kubeconfig-B"
o="$(run "$D" overview --config "$W/c.env")"
check "overview: A は接続中・OpenShift の版・稼働 1/2" bash -c 'grep -E "^A +接続中 +4.21.46 +1/2 稼働" <<<"$0" >/dev/null' "$o"
check "overview: B は未ログイン" bash -c 'grep -E "^B +未ログイン" <<<"$0" >/dev/null' "$o"
check "overview: verify 未実行を知らせる" grep -q "verify: まだ実行していません" <<<"$o"
o="$(run "$D" preflight --site A --config "$W/c.env")"
check "preflight: A は全部 OK で rc=0" bash -c 'grep -q "preflight: すべて OK" <<<"$0" && grep -q "rc=0" <<<"$0"' "$o"
o="$(run "$D" preflight --site B --config "$W/c.env")"
check "preflight: 未ログインは NG で rc=1・直し方を示す" bash -c 'grep -q "未ログイン (./droneshop.sh login --site B)" <<<"$0" && grep -q "rc=1" <<<"$0"' "$o"
o="$(run env FAKE_SC=none "$D" preflight --site A --config "$W/c.env")"
check "preflight: StorageClass なしは NG" bash -c 'grep -q "既定の StorageClass がありません" <<<"$0" && grep -q "rc=1" <<<"$0"' "$o"
# どれか 1 つのサイトだけ API を入れても動く (空のサイトは対象外)
printf 'SITES="A B C DH"\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\n' > "$W/one.env"
o="$(run "$D" up --dry-run --only login --config "$W/one.env")"
check "API が 1 サイトだけでも、そのサイトだけで動き、対象外を知らせる" bash -c 'grep -q "sites=\[B\]" <<<"$0" && grep -q "対象外: A C DH" <<<"$0" && grep -q "rc=0" <<<"$0"' "$o"
o="$(run "$D" overview --config "$W/one.env")"
check "overview も、API があるサイトだけを出す" bash -c '! grep -E "^(A|C|DH) " <<<"$0" >/dev/null && grep -E "^B " <<<"$0" >/dev/null' "$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
