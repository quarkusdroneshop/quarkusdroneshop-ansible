#!/usr/bin/env python3
"""OpenMetadata: テストケースを論理テストスイート (既定: 全テストケース) に登録する。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-add-to-suite.py            # ドライラン (登録済みか未登録かを表示)
  python3 script/openmetadata-add-to-suite.py --apply    # 未登録のものだけを登録する

add-tests.py はテストケースを作るだけで、論理スイートには登録しない。
スイートに入っていないテストは、そのスイートのパイプラインでは実行されない。
既定は読み取りのみ。--apply を付けた時だけ PUT する (登録済みのものは触らない)。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")

# add-tests.py の TESTS から、対象の (テーブル FQN, テスト名) を取り込む
sys.dont_write_bytecode = True
import importlib.util  # noqa: E402

_spec = importlib.util.spec_from_file_location(
    "add_tests", os.path.join(os.path.dirname(os.path.abspath(__file__)), "openmetadata-add-tests.py"))
_src = open(_spec.origin, encoding="utf-8").read()
# add-tests.py は import 時に環境変数を要求する場合があるため、TESTS の定義部分だけを評価する
_head = _src.split("class OM:")[0]
_ns = {}
exec(compile(_head, _spec.origin, "exec"), _ns)
ALL_TESTS = _ns["TESTS"]

DEFAULT_NAMES = [
    "bsite-component-stock-events-has-data",
    "bsite-component-stock-current-has-data",
    "asite-order-events-history-has-data",
    "asite-order-events-current-has-data",
]


def call(method, path, body=None, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(
        url, method=method, data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:400]}


ap = argparse.ArgumentParser()
ap.add_argument("--suite", default="全テストケース", help="論理テストスイートの名前")
ap.add_argument("--tests", default=",".join(DEFAULT_NAMES), help="登録するテスト名 (カンマ区切り)")
ap.add_argument("--apply", action="store_true", help="実際に登録する (既定はドライラン)")
args = ap.parse_args()

code, suite = call("GET", f"dataQuality/testSuites/name/{urllib.parse.quote(args.suite, safe='')}")
if code != 200:
    sys.exit(f"スイート取得失敗 HTTP {code}: {suite.get('error', '')}")
print(f"スイート: {suite['name']}  id={suite['id']}  logical={not suite.get('basic', suite.get('executable', False))}")

# 現在の登録済みテストケース (ページング)
members, after = set(), None
while True:
    q = {"testSuiteId": suite["id"], "limit": 100}
    if after:
        q["after"] = after
    code, page = call("GET", "dataQuality/testCases/search/list", **q)
    if code != 200:
        code, page = call("GET", "dataQuality/testCases", **q)
    if code != 200:
        sys.exit(f"登録済み一覧の取得失敗 HTTP {code}: {page.get('error', '')}")
    members |= {t["fullyQualifiedName"] for t in page.get("data", [])}
    after = (page.get("paging") or {}).get("after")
    if not after:
        break
print(f"登録済み: {len(members)} 件\n")

by_name = {t["name"]: t for t in ALL_TESTS}
to_add = []
for name in [n.strip() for n in args.tests.split(",") if n.strip()]:
    t = by_name.get(name)
    if not t:
        print(f"  ?  {name}: add-tests.py に定義がありません")
        continue
    fqn = f"{t['table']}.{t['column']}.{name}" if t.get("column") else f"{t['table']}.{name}"
    code, tc = call("GET", f"dataQuality/testCases/name/{urllib.parse.quote(fqn, safe='')}")
    if code != 200:
        print(f"  x  {name}: テストケースが見つかりません (HTTP {code}) {fqn}")
        continue
    if tc["fullyQualifiedName"] in members:
        print(f"  =  {name}: 登録済み")
    else:
        print(f"  +  {name}: 未登録 → 登録対象")
        to_add.append(tc["id"])

if not to_add:
    print("\n登録するものはありません")
    sys.exit(0)
if not args.apply:
    print(f"\nドライランです。{len(to_add)} 件を登録するには --apply を付けてください。")
    sys.exit(0)

code, res = call("PUT", "dataQuality/testCases/logicalTestCases",
                 {"testSuiteId": suite["id"], "testCaseIds": to_add})
print(f"\n登録: HTTP {code}" + ("" if code < 300 else f" {res.get('error', '')}"))
sys.exit(0 if code < 300 else 1)
