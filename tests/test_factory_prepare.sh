#!/usr/bin/env bash
# 工場デモの準備: B の DB はアプリの配備より前に作ること、C の依頼トピックが手順に入っていることを試す (偽の oc)。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"
cat > "$W/bin/oc" <<'OC'
#!/bin/bash
echo "$*" >> "$OC_LOG"
case "$*" in
  "whoami --show-server") echo x ;;
  "get secret production-db"*) exit 1 ;;
  "get pod -n"*) echo pod/db-0 ;;
  exec*|create*) cat >/dev/null ;;
esac
exit 0
OC
chmod +x "$W/bin/oc"
demo() { : > "$W/log"; env PATH="$W/bin:$PATH" OC_LOG="$W/log" ASSUME_YES=1 "$ROOT/script/factory-demo.sh" "$@" --apply >"$W/out" 2>&1; }

demo db --site B
check "db: 成功する" test $? = 0
check "db: Secret production-db を作る" grep -q "^create secret generic production-db" "$W/log"
check "db: トピックは変えない" bash -c "! grep -q kafka-topics '$W/log'"
demo prepare --site C
check "C の prepare: 成功する" test $? = 0
check "C の prepare: 依頼トピックを適用する" grep -q "^apply -f .*kafka-topics-hq.yaml" "$W/log"
check "C の prepare: DB と Secret は作らない" bash -c "! grep -qE '^(create|exec)' '$W/log'"
demo link --site C
check "C の link は、受け付けない" test $? != 0

printf 'SITES="B C"\nSITE_B_API=https://api.ocp.bbbbb.sandbox1.opentlc.com:6443\nSITE_C_API=https://api.ocp.ccccc.sandbox1.opentlc.com:6443\n' > "$W/c.env"
o="$(env PATH="$W/bin:$PATH" OC_LOG="$W/log" DRONESHOP_STATE_DIR="$W/state" "$ROOT/droneshop.sh" up --dry-run --only cicd,factory-prepare --config "$W/c.env" 2>&1)"
db="$(grep -n "(B) .*factory-demo.sh db" <<<"$o" | head -1 | cut -d: -f1)"
dep="$(grep -n "(B) .*pipeline deploy" <<<"$o" | head -1 | cut -d: -f1)"
check "cicd: B の DB を、配備より前に用意する" test -n "$db" -a -n "$dep" -a "${db:-9999}" -lt "${dep:-0}"
check "cicd: C では DB を作らない" bash -c "! grep -q '(C) .*factory-demo.sh db' <<<\"\$1\"" _ "$o"
check "factory-prepare: C でも実行する" grep -q "(C) .*factory-demo.sh prepare --site C" <<<"$o"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
