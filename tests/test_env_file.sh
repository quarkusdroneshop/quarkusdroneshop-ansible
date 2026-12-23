#!/usr/bin/env bash
# script/lib/env-file.sh (source.env の壊れた行の修復) を試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
. "$ROOT/script/lib/env-file.sh"
printf '# source.env\nAMQ_STREAMS=y\nDEBUG=-vCLUSTER_DOMAIN_NAME=ocp.x.example.com\nTOKEN=abc\nCLUSTER_DOMAIN_NAME=ocp.x.example.com\n' > "$W/a.env"
o="$(env_file_repair "$W/a.env")"
check "つながった行を、2 行に分ける" bash -c "grep -qx 'DEBUG=-v' '$W/a.env' && [ \"\$(grep -c '^CLUSTER_DOMAIN_NAME=' '$W/a.env')\" = 2 ]"
check "直したことを、表示する" grep -q "壊れた行" <<<"$o"
check "TOKEN など、ほかの行は、変えない" bash -c "grep -qx 'TOKEN=abc' '$W/a.env' && grep -qx 'AMQ_STREAMS=y' '$W/a.env'"
cp "$W/a.env" "$W/before"; o="$(env_file_repair "$W/a.env")"
check "2 回目は、何も変えない (冪等)" bash -c "cmp -s '$W/a.env' '$W/before' && [ -z '$o' ]"
printf 'DEBUG=-v' > "$W/b.env"
env_file_repair "$W/b.env" >/dev/null; echo "CLUSTER_DOMAIN_NAME=ocp.y" >> "$W/b.env"
check "最後の改行が無いファイルは、改行を補う (追記しても、つながらない)" bash -c "grep -qx 'DEBUG=-v' '$W/b.env' && grep -qx 'CLUSTER_DOMAIN_NAME=ocp.y' '$W/b.env'"
check "ファイルが無くても、失敗しない" env_file_repair "$W/none.env"
check "ocpdeploy.sh の setup が、この修復を呼ぶ" grep -q "env_file_repair" "$ROOT/script/ocpdeploy.sh"
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
