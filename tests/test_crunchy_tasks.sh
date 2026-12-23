#!/usr/bin/env bash
# tasks/crunchy-operator-install.yml: -t postgres だけで実行しても、OperatorGroup が先に作られ、待つタスクも飛ばされないこと
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
Y="$ROOT/tasks/crunchy-operator-install.yml"
chk() { python3 -I - "$Y" "$1" <<'PY'
import sys, yaml
t = yaml.safe_load(open(sys.argv[1])); n = [x["name"] for x in t]; w = sys.argv[2]
if w == "tags":   # 全タスクが postgres タグを持つ (持たないと -t postgres で飛ばされる)
    bad = [x["name"] for x in t if "postgres" not in (x.get("tags") or [])]; sys.exit(1 if bad else 0)
if w == "og":     # OperatorGroup を作るタスクが、Subscription より前
    i = [k for k, x in enumerate(n) if "OperatorGroup" in x]; j = [k for k, x in enumerate(n) if "subscription" in x and "Create" in x]
    sys.exit(0 if i and j and i[0] < j[0] else 1)
if w == "wait":   # CSV と CRD の待ちが、Subscription より後
    j = [k for k, x in enumerate(n) if "Create Crunchy Postgres for Kubernetes subscription" in x][0]
    sys.exit(0 if all(k > j for k, x in enumerate(n) if x.startswith("Wait for")) else 1)
PY
}
check "全タスクに postgres タグがある (-t postgres で飛ばされない)" chk tags
check "OperatorGroup は、Subscription より前に作る" chk og
check "待つタスクは、Subscription の後" chk wait
check "CSV を待つタスクは、空の出力を from_json しない (CSV ができる前でも、落ちずに、待つ)" python3 -I - "$Y" <<'PY'
import sys, yaml
t = yaml.safe_load(open(sys.argv[1]))
x = [k for k in t if k["name"] == "Wait for Crunchy CSV to succeed"][0]
assert "from_json" not in x["until"] and x.get("failed_when") is False and "jsonpath" in x["shell"]
PY
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
