#!/usr/bin/env bash
# droneshop.sh の factory-enable ステージ
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; W=$(mktemp -d); ok=0; ng=0
check() { if "${@:2}"; then echo "  OK   $1"; ok=$((ok+1)); else echo "  NG   $1"; ng=$((ng+1)); fi; }
fn="$(sed -n '/^factory_enable() {/,/^}/p' "$ROOT/droneshop.sh")"
# $1=サイト $2=有効化済みのキー $3=無い Deployment
run() {
  ( DRY_RUN=0; DEMO_NS=ns; SCRIPTS=S; HAVE="$2"; MISSING="$3"
    site_kc() { echo "kc-$1"; }; warn() { echo "WARN $*"; }; in_site() { shift; echo "RUN $*"; }
    oc() { case "$*" in
        *"get configmap"*) for k in $HAVE; do [[ "$*" == *"$k"* && "$KUBECONFIG" == "kc-${k%%:*}" ]] && echo true; [[ "${k#*:}" != "$k" && "$*" == *".${k#*:}}"* && "$KUBECONFIG" == "kc-${k%%:*}" ]] && echo true; done; return 0 ;;
        *"get deployment $MISSING "*) return 1 ;; esac; }
    eval "$fn"; factory_enable "$1" )
}
o="$(run B "" none)"; check "B: 未有効なら enable を実行" grep -q "RUN S/factory-demo.sh enable --site B --apply" <<<"$o"
o="$(run B "B:DRONESHOP_FACADE_ENABLED" none)"; check "B: 有効化済みなら何もしない" bash -c '! grep -q RUN <<<"$1"' _ "$o"
o="$(run B "" qdca10)"; check "B: 未配備でも、先に有効にする" grep -q "RUN S/factory-demo.sh enable --site B --apply" <<<"$o"
o="$(run A "" none)"; check "A: B が無効なら飛ばす" bash -c 'grep -q WARN <<<"$1" && ! grep -q RUN <<<"$1"' _ "$o"
o="$(run A "B:DRONESHOP_FACADE_ENABLED" none)"; check "A: B が有効なら enable を実行" grep -q "RUN S/factory-demo.sh enable --site A --apply" <<<"$o"
check "up の計画は automation の後に B、A" grep -q 'automation:A,B,C,DH factory-enable:B,A gitops:DH' "$ROOT/droneshop.sh"
# factory-demo.sh enable: 偽の oc で、未配備のときの動きを確かめる
mkdir "$W/bin"
cat > "$W/bin/oc" <<'OC'
#!/bin/bash
echo "$*" >> "$OC_LOG"
case "$*" in
  "whoami --show-server") echo x ;;
  "get deployment "*) case " $DEPLOYED " in *" $3 "*) exit 0 ;; *) exit 1 ;; esac ;;
  "get route web-audience"*) [ -n "$ROUTE" ] && echo "$ROUTE" || exit 1 ;;
  "get ingresses.config"*) echo apps.example.com ;;
  "get pod -n"*) echo pod/db-0 ;;
  exec*) cat >/dev/null ;;
esac
exit 0
OC
chmod +x "$W/bin/oc"
# factory-demo.sh は、隣の counter のリポジトリの SQL を読む。テスト用の置き場所に、スクリプトと仮の SQL を置く
mkdir -p "$W/ws/ansible/script" "$W/ws/quarkusdroneshop-counter/src/main/resources/db"
cp "$ROOT/script/factory-demo.sh" "$W/ws/ansible/script/"
mkdir -p "$W/ws/ansible/script/lib"; cp "$ROOT/script/lib/demo-ns.sh" "$W/ws/ansible/script/lib/"
echo "select 1;" > "$W/ws/quarkusdroneshop-counter/src/main/resources/db/factory-integration.sql"
demo() { : > "$W/log"; env PATH="$W/bin:$PATH" OC_LOG="$W/log" ASSUME_YES=1 NAMESPACE=ns DEPLOYED="$2" ROUTE="${3:-}" "$W/ws/ansible/script/factory-demo.sh" enable --site "$1" --apply >"$W/out" 2>&1; }
demo B ""; rc=$?
check "enable B: 未配備でも成功する" [ $rc = 0 ]
check "enable B: 値は設定し、再起動はしない" bash -c "grep -q DRONESHOP_FACADE_ENABLED '$W/log' && ! grep -q 'rollout restart' '$W/log'"
demo B "qdca10"
check "enable B: 配備済みのものだけ再起動する" grep -qx "rollout restart deployment/qdca10 -n ns" "$W/log"
demo A ""; rc=$?
check "enable A: 未配備でも成功する" [ $rc = 0 ]
check "enable A: Route が無ければ、標準の名前を入れる" grep -q 'https://web-audience-ns.apps.example.com/audience' "$W/log"
demo A "counter web" aud.example.org
check "enable A: Route があれば、そのホスト名" grep -q 'https://aud.example.org/audience' "$W/log"
check "enable A: 配備済みなら再起動する" grep -qx "rollout restart deployment/counter deployment/web -n ns" "$W/log"
command rm -rf "$W"; echo "結果: $ok 件 OK / $ng 件 NG"; [ $ng = 0 ]
