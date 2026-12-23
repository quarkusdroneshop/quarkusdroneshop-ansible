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
check ".env が無ければ、警告して起動しない" bash -c "SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'semaphore/.env がありません'"
touch "$ROOT/semaphore/.env"
check "dry-run は、起動のコマンドを表示するだけ" bash -c "PATH='$W/bin':\$PATH SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --dry-run --config '$W/c.env' 2>&1 | grep -q 'dry-run.*up -d --build'; [ ! -e '$W/calls' ]"
check "実行では、docker compose up -d --build を呼ぶ" bash -c "PATH='$W/bin':\$PATH SEMAPHORE=1 '$ROOT/droneshop.sh' up --only disk --config '$W/c.env' >/dev/null 2>&1; grep -q 'docker compose up -d --build' '$W/calls'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
