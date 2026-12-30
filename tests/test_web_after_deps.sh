#!/usr/bin/env bash
# web の Pipeline を、依存するアプリの配備後に作ること (cicd-web) を、--dry-run と偽の関数で試す。クラスタには接続しない。
#   使い方: ./tests/test_web_after_deps.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
printf 'SITE_A_API=https://api.a.test:6443\nSITE_B_API=https://api.b.test:6443\nSITE_C_API=https://api.c.test:6443\n' > "$W/c.env"
run() { env DRONESHOP_STATE_DIR="$W/state" CLUSTER_GUARD_DIR="$W/guard" "$ROOT/droneshop.sh" up --dry-run --config "$W/c.env" "$@" 2>&1; }
a_apps() { grep '(A) .*PIPELINE_APPS=' <<<"$o"; }
o="$(run --only cicd,cicd-web)"
check "cicd の A は、web を含めない" bash -c "grep '(A) .*PIPELINE_APPS=' <<<\"\$1\" | head -1 | grep -qv web" _ "$o"
check "cicd-web が、web を作る" grep -q '(A) .*PIPELINE_APPS=web ' <<<"$o"
o="$(run --only cicd)"
check "--only cicd では、cicd が web も作る" bash -c "grep -q '(A) .*PIPELINE_APPS=web counter' <<<\"\$1\"" _ "$o"
o="$(run --only cicd,cicd-web --skip cicd-web)"
check "--skip cicd-web では、cicd が web も作る" bash -c "grep -q '(A) .*PIPELINE_APPS=web counter' <<<\"\$1\"" _ "$o"

# 待ちの処理だけを取り出して試す
eval "$(sed -n '/^wait_web_dependencies() {/,/^}/p;/^deploy_name_of() {/p' "$ROOT/droneshop.sh")"
DRY_RUN=0; WEB_WAIT_INTERVAL=1; WEB_WAIT_SECONDS=3
site_apps() { case "$1" in A) echo "web counter" ;; B) echo "qdca10" ;; esac; }
site_ns() { echo ns; }; say() { echo "$*"; }; warn() { echo "WARN $*"; }; cmd() { echo "$*"; }
sleep() { echo x >> "$W/slept"; }
oc_site() { [ "$4" = counter ] || [ -f "$W/slept" ] || return 1; echo 1; }
o="$(wait_web_dependencies)"
check "動いていないアプリを待つ" grep -q 'qdca10(B)' <<<"$o"
check "動いたら、警告なしで進む" bash -c "! grep -q WARN <<<\"\$1\"" _ "$o"
oc_site() { return 1; }
o="$(wait_web_dependencies)"; rc=$?
check "上限を超えたら、警告して進む" bash -c "[ $rc = 0 ] && grep -q WARN <<<\"\$1\"" _ "$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
