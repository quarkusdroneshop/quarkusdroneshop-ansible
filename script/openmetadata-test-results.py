#!/usr/bin/env python3
"""OpenMetadata: テストケースの直近の結果 (Success/Failed/Aborted) と結果メッセージを表示する (読み取り専用)。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-test-results.py                   # 新しい has-data 4 件
  python3 script/openmetadata-test-results.py --all             # 全テストケース (スイート) を一覧
  python3 script/openmetadata-test-results.py --tests a,b       # 名前を指定

GET のみ。何も作成・変更・実行しない。
"""
import argparse
import importlib.util
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")

sys.dont_write_bytecode = True
_here = os.path.dirname(os.path.abspath(__file__))
# add-tests.py の TESTS 定義部分だけを評価して取り込む (class OM より前)
_g = {"__file__": os.path.join(_here, "x")}
exec(compile(open(os.path.join(_here, "openmetadata-add-tests.py"), encoding="utf-8").read()
             .split("class OM:")[0], "add-tests", "exec"), _g)
ALL_TESTS = _g["TESTS"]

DEFAULT_NAMES = [
    "asite-order-events-history-has-data",
    "asite-order-events-current-has-data",
    "bsite-component-stock-events-has-data",
    "bsite-component-stock-current-has-data",
]


def get(path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:300]}


def ts(ms):
    return datetime.fromtimestamp(ms / 1000, timezone.utc).strftime("%m-%d %H:%M") if ms else "-"


def show(tc):
    r = tc.get("testCaseResult") or {}
    status = r.get("testCaseStatus", "(結果なし)")
    mark = {"Success": "OK ", "Failed": "NG ", "Aborted": "ABT"}.get(status, "-- ")
    vals = ", ".join(f"{v.get('name')}={v.get('value')}" for v in (r.get("testResultValue") or []))
    msg = (r.get("result") or "").replace("\n", " ")[:90]
    print(f"{mark} {status:<9} {ts(r.get('timestamp'))}  {tc['name']}")
    if vals or msg:
        print(f"      {vals}  {msg}".rstrip())
    return status


ap = argparse.ArgumentParser()
ap.add_argument("--all", action="store_true", help="全テストケースを一覧する (失敗/未実行を末尾に集計)")
ap.add_argument("--tests", default=",".join(DEFAULT_NAMES))
args = ap.parse_args()

counts = {}
if args.all:
    after = None
    while True:
        q = {"fields": "testCaseResult", "limit": 100}
        if after:
            q["after"] = after
        code, page = get("dataQuality/testCases", **q)
        if code != 200:
            sys.exit(f"取得失敗 HTTP {code}: {page.get('error', '')}")
        for tc in sorted(page.get("data", []), key=lambda t: t["name"]):
            s = show(tc)
            counts[s] = counts.get(s, 0) + 1
        after = (page.get("paging") or {}).get("after")
        if not after:
            break
else:
    by_name = {t["name"]: t for t in ALL_TESTS}
    for name in [n.strip() for n in args.tests.split(",") if n.strip()]:
        t = by_name.get(name)
        if not t:
            print(f"?   {name}: add-tests.py に定義がありません")
            continue
        fqn = f"{t['table']}.{t['column']}.{name}" if t.get("column") else f"{t['table']}.{name}"
        code, tc = get(f"dataQuality/testCases/name/{urllib.parse.quote(fqn, safe='')}",
                       fields="testCaseResult")
        if code != 200:
            print(f"x   {name}: 取得失敗 HTTP {code}")
            continue
        s = show(tc)
        counts[s] = counts.get(s, 0) + 1
print("\n集計: " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))
