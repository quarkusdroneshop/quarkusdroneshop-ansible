#!/usr/bin/env bash
# script/rundeck-run.sh と、jobs.json のコマンドに、引用符・$(...)・代入が無いことを試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok=0; ng=0
check() { if "${@:2}"; then ok=$((ok+1)); echo "  OK   $1"; else ng=$((ng+1)); echo "  NG   $1"; fi; }
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
mkdir -p "$W/script"; cp "$ROOT/script/rundeck-run.sh" "$W/script/"
printf '#!/bin/sh\necho "ARGS: $*"\n' > "$W/droneshop.sh"; chmod +x "$W/droneshop.sh"
r() { "$W/script/rundeck-run.sh" "$@" 2>&1 | grep '^ARGS'; }
check "dry-run、from/skip が空: up --dry-run だけ" [ "$(r --mode=dry-run --from= --skip=)" = "ARGS: up --dry-run" ]
check "実行 + from + skip" [ "$(r --mode=実行 --from=operators --skip=platform,skupper-link)" = "ARGS: up --from operators --skip platform,skupper-link" ]
check "only + dry-run" [ "$(r --mode=dry-run --only=disk)" = "ARGS: up --dry-run --only disk" ]
check "不明な引数は、失敗" bash -c "! '$W/script/rundeck-run.sh' --bad >/dev/null 2>&1"
check "jobs.json の、コマンドに、引用符・\$(...)・シェルの代入が無い" python3 - "$ROOT/rundeck/jobs.json" <<'PY'
import json,re,sys
for j in json.load(open(sys.argv[1])):
    c=j["sequence"]["commands"][0]["exec"]
    assert not re.search(r"""["'`]|\$\(""",c), (j["name"],c)
    assert not re.search(r"(^|&& )[A-Z_]+=\S*\s*(&&|$)", c), (j["name"],c)
PY
echo "結果: $ok 件 OK / $ng 件 NG"; [ "$ng" = 0 ]
