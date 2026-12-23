#!/usr/bin/env bash
# droneshop.sh up の SEMAPHORE=1 (Semaphore UI の起動) を、dry-run と偽の docker で試す。クラスターにも本物の Docker にも、触らない。
#   使い方: ./tests/test_semaphore_up.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"; command rm -f "$ROOT/semaphore/.env"' EXIT
[ -e "$ROOT/semaphore/.env" ] && { echo "semaphore/.env が既にあるため、テストを中止します (消さないため)"; exit 1; }
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
mkdir "$W/bin"; printf '#!/bin/sh\n[ "$1" = compose ] && [ "$2" = version ] && exit 0\necho "docker $*" >> "%s/calls"\nexit 0\n' "$W" > "$W/bin/docker"; chmod +x "$W/bin/docker"
up() { "$ROOT/droneshop.sh" up --only disk "$@" --config "$W/c.env" 2>&1; }
check "SEMAPHORE が無ければ、何も起動しない" bash -c "! '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -qi semaphore"
check ".env が無いとき、dry-run は、作らず、作ると表示する" bash -c "PATH='$W/bin':\$PATH SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'dry-run.*semaphore/.env を、ランダム' && [ ! -e '$ROOT/semaphore/.env' ]"
PATH="$W/bin:$PATH" SEMAPHORE=1 "$ROOT/droneshop.sh" up --only disk --config "$W/c.env" > "$W/out" 2>&1
check ".env が無ければ、自動で作る (権限 0600)" bash -c "[ -f '$ROOT/semaphore/.env' ] && [ \"\$(stat -f %Lp '$ROOT/semaphore/.env' 2>/dev/null || stat -c %a '$ROOT/semaphore/.env')\" = 600 ]"
check "必須の 4 項目が、空でなく、互いに違う" python3 - "$ROOT/semaphore/.env" <<'PY'
import sys
d = dict(l.rstrip("\n").split("=", 1) for l in open(sys.argv[1]) if "=" in l)
keys = ["SEMAPHORE_ADMIN_PASSWORD", "SEMAPHORE_ACCESS_KEY_ENCRYPTION", "SEMAPHORE_COOKIE_HASH", "SEMAPHORE_COOKIE_ENCRYPTION"]
vals = [d.get(k, "") for k in keys]
sys.exit(0 if all(vals) and len(set(vals)) == 4 and len(d["SEMAPHORE_ACCESS_KEY_ENCRYPTION"]) >= 44 else 1)
PY
check "パスワードと鍵を、画面に出さない" bash -c "pw=\$(sed -n 's/^SEMAPHORE_ADMIN_PASSWORD=//p' '$ROOT/semaphore/.env'); k=\$(sed -n 's/^SEMAPHORE_COOKIE_HASH=//p' '$ROOT/semaphore/.env'); [ -n \"\$pw\" ] && ! grep -qF \"\$pw\" '$W/out' && ! grep -qF \"\$k\" '$W/out'"
echo "KEEP=1" >> "$ROOT/semaphore/.env"
PATH="$W/bin:$PATH" SEMAPHORE=1 "$ROOT/droneshop.sh" up --only disk --config "$W/c.env" >/dev/null 2>&1
check "あれば、変えない" grep -q "^KEEP=1$" "$ROOT/semaphore/.env"
command rm -f "$W/calls"
check "dry-run は、起動のコマンドを表示するだけ" bash -c "PATH='$W/bin':\$PATH SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'dry-run.*up -d --build'; [ ! -e '$W/calls' ]"
check "実行では、docker compose up -d --build を呼ぶ" bash -c "PATH='$W/bin':\$PATH SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --config '$W/c.env' >/dev/null 2>&1; grep -q 'docker compose up -d --build' '$W/calls'"
check "compose.yaml は、廃止された bolt を使わず、sqlite を使う" bash -c "! grep -qE '^ *SEMAPHORE_DB_DIALECT: *bolt' '$ROOT/semaphore/compose.yaml' && grep -qE '^ *SEMAPHORE_DB_DIALECT: *sqlite' '$ROOT/semaphore/compose.yaml'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
