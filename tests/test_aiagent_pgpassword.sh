#!/usr/bin/env bash
# PostgreSQL のパスワード生成が、set -euo pipefail の下でも終了せず、24 文字の英数字になる
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
line="$(grep -m1 '^        PG_PASSWORD="$(python3' "$ROOT/script/aiagent.sh")"
out="$(bash -c "set -euo pipefail; $line; printf '%s' \"\$PG_PASSWORD\"")"; rc=$?
if [ -n "$line" ] && [ $rc = 0 ] && [[ "$out" =~ ^[A-Za-z0-9]{24}$ ]]; then echo "結果: 1 件 OK / 0 件 NG"; else echo "結果: 0 件 OK / 1 件 NG (rc=$rc)"; exit 1; fi
