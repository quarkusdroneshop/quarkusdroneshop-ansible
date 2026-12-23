#!/usr/bin/env bash
# droneshop.sh up の RUNDECK=1 (Rundeck の起動) を、dry-run と偽の docker で試す。クラスターにも本物の Docker にも、触らない。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
R="$ROOT/rundeck"
W="$(mktemp -d)"; trap 'command rm -rf "$W"; command rm -f "$R/.env" "$R/realm.properties"' EXIT
[ -e "$R/.env" ] || [ -e "$R/realm.properties" ] && { echo "rundeck/.env か realm.properties が既にあるため、テストを中止します (消さないため)"; exit 1; }
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
mkdir "$W/bin"; printf '#!/bin/sh\n[ "$1" = compose ] && [ "$2" = version ] && exit 0\necho "docker $*" >> "%s/calls"\nexit 0\n' "$W" > "$W/bin/docker"; chmod +x "$W/bin/docker"
check "RUNDECK が無ければ、何も起動しない" bash -c "! '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -qi rundeck"
check "dry-run は、作らず、作ると表示する" bash -c "PATH='$W/bin':\$PATH RUNDECK=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'dry-run.*rundeck/.env と realm.properties を、ランダム' && [ ! -e '$R/.env' ]"
PATH="$W/bin:$PATH" RUNDECK=1 "$ROOT/droneshop.sh" up --only disk --config "$W/c.env" > "$W/out" 2>&1
check ".env は 0600、realm.properties は 0644 で、自動で作る" bash -c "[ \"\$(stat -f %Lp '$R/.env' 2>/dev/null || stat -c %a '$R/.env')\" = 600 ] && [ -f '$R/realm.properties' ]"
check "realm.properties は、admin と .env のパスワードが一致する" bash -c "pw=\$(sed -n 's/^RUNDECK_ADMIN_PASSWORD=//p' '$R/.env'); [ -n \"\$pw\" ] && grep -qF \"admin: \$pw,user,admin\" '$R/realm.properties'"
check "パスワードを、画面に出さない" bash -c "pw=\$(sed -n 's/^RUNDECK_ADMIN_PASSWORD=//p' '$R/.env'); ! grep -qF \"\$pw\" '$W/out'"
echo "KEEP=1" >> "$R/.env"
PATH="$W/bin:$PATH" RUNDECK=1 "$ROOT/droneshop.sh" up --only disk --config "$W/c.env" >/dev/null 2>&1
check "あれば、変えない" grep -q "^KEEP=1$" "$R/.env"
command rm -f "$W/calls"
check "dry-run は、起動のコマンドを表示するだけ" bash -c "PATH='$W/bin':\$PATH RUNDECK=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'dry-run.*up -d --build'; [ ! -e '$W/calls' ]"
check "実行では、docker compose up -d --build を呼ぶ" bash -c "PATH='$W/bin':\$PATH RUNDECK=1 '$ROOT/droneshop.sh' up --only disk --config '$W/c.env' >/dev/null 2>&1; grep -q 'docker compose up -d --build' '$W/calls'"
check "compose.yaml: .droneshop だけ書き込み可、リポジトリは読み取り専用、realm.properties を渡す" bash -c "grep -q '\.\.:/repo:ro' '$R/compose.yaml' && grep -qE '\.\./\.droneshop:/repo/\.droneshop\$' '$R/compose.yaml' && grep -q 'realm.properties:/home/rundeck/server/config/realm.properties:ro' '$R/compose.yaml'"
check "jobs.json は、JSON で、全ジョブが、/repo で実行する" python3 - "$R/jobs.json" <<'PY'
import json,sys
for j in json.load(open(sys.argv[1])):
    assert "cd /repo" in j["sequence"]["commands"][0]["exec"], j["name"]
PY
check "通しで実行するジョブがあり、既定は dry-run で、コンテナで動かないステージを飛ばす" python3 - "$R/jobs.json" <<'PY'
import json,sys
j=[x for x in json.load(open(sys.argv[1])) if "通しで" in x["name"]][0]
o={x["name"]:x for x in j["options"]}
assert o["mode"]["value"]=="dry-run" and "platform" in o["skip"]["value"] and "skupper-link" in o["skip"]["value"]
assert "rundeck-run.sh" in j["sequence"]["commands"][0]["exec"] and "--from=" in j["sequence"]["commands"][0]["exec"]
PY
check "compose.yaml: 兄弟のリポジトリ 4 つを、/ の直下に、読み取り専用で入れる (doctor が、../x で見る)" bash -c "for r in tekton-pipelines datamesh-dataproducts developerhub-skeleton datamesh-ai-agent-platform; do grep -q \"target: /\$r, read_only: true\" '$R/compose.yaml' || exit 1; done"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
