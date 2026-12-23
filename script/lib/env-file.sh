#!/bin/bash
# script/lib/env-file.sh — source.env (podman run --env-file が読む KEY=値 のファイル) の、壊れた行を直す。
#   最後の行に、改行が無いまま、あとから「KEY=値」を追記すると、前の行とつながる。
#   例: DEBUG=-vCLUSTER_DOMAIN_NAME=ocp.xxx  → ansible-playbook に、-vCLUSTER_DOMAIN_NAME=... が渡り、"unrecognized arguments" で失敗する
# 使い方: source script/lib/env-file.sh; env_file_repair <file>   (直したときは、標準出力に、1 行のメッセージ)
env_file_repair() {
    [ -f "$1" ] || return 0
    python3 -I - "$1" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
fixed = re.sub(r'^(DEBUG=-v+)(?=[A-Z][A-Z0-9_]*=)', r'\1\n', s, flags=re.M)   # DEBUG の値に、次の KEY=値 が、つながっている
if fixed and not fixed.endswith("\n"):
    fixed += "\n"                                                              # 最後の行の改行が、無い
if fixed != s:
    open(p, "w", encoding="utf-8").write(fixed)
    print("  %s の壊れた行 (改行の欠け) を直しました" % p.rsplit("/", 1)[-1])
PY
}
