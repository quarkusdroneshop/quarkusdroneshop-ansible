#!/usr/bin/env bash
# Semaphore の起動 (SEMAPHORE=1) が、動く Compose を選ぶことを、dry-run と偽のコマンドで試す。Docker には触らない。
#   docker compose → docker-compose → Docker Desktop の Compose の順に、実際に動くもの (version が成功するもの) を選ぶ。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir "$W/bin"
printf 'SITES="A"\nSITE_A_API=https://api.ocp.aaaaa.sandbox1.opentlc.com:6443\n' > "$W/c.env"
mk() { printf '#!/bin/sh\n%s\n' "$2" > "$1"; chmod +x "$1"; }
mk "$W/good" 'exit 0'
dry() { env PATH="$W/bin:$PATH" SEMAPHORE=1 "$@" "$ROOT/droneshop.sh" up --only disk --dry-run --config "$W/c.env" 2>&1; }

# docker compose は使えない (プラグイン無し)。docker-compose は壊れている
mk "$W/bin/docker" 'exit 1'
mk "$W/bin/docker-compose" 'exit 1'
o="$(dry DOCKER_COMPOSE_BIN="$W/good")"
check "docker compose も docker-compose も動かないとき、Docker Desktop の Compose を使う" grep -q "$W/good up -d --build" <<<"$o"
check "動かないものを、選ばない" bash -c "! grep -q 'docker-compose up' <<<'$o' && ! grep -q 'docker compose up' <<<'$o'"

# docker compose が動く
mk "$W/bin/docker" '[ "$1" = compose ] && [ "$2" = version ] && exit 0; exit 0'
o="$(dry DOCKER_COMPOSE_BIN="$W/good")"
check "docker compose が動くなら、それを使う" grep -q "docker compose up -d --build" <<<"$o"

# docker-compose だけ動く
mk "$W/bin/docker" 'exit 1'
mk "$W/bin/docker-compose" 'exit 0'
o="$(dry DOCKER_COMPOSE_BIN="$W/none")"
check "docker-compose が動くなら、それを使う" grep -q "docker-compose up -d --build" <<<"$o"

# どれも無い
mk "$W/bin/docker-compose" 'exit 1'
o="$(dry DOCKER_COMPOSE_BIN="$W/none")"
check "どれも動かないとき、探した場所を示して、起動しない (up は続ける)" bash -c "grep -q '動く docker compose が見つかりません' <<<'$o' && ! grep -q 'up -d --build' <<<'$o' && grep -q 'dry-run の結果' <<<'$o'"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
