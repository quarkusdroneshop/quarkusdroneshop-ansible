#!/usr/bin/env python3
"""OpenMetadata: テストが 1 件もないテーブルを一覧する (読み取り専用)。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-test-coverage.py

GET のみ。何も作成・変更しない。
"""
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")


def get(path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"HTTP {e.code}: {url}\n{e.read().decode(errors='replace')[:500]}")


def paged(path, **params):
    after = None
    while True:
        q = dict(params, limit=100)
        if after:
            q["after"] = after
        page = get(path, **q)
        yield from page.get("data", [])
        after = (page.get("paging") or {}).get("after")
        if not after:
            return


tables = {t["fullyQualifiedName"]: t for t in paged("tables")}
covered = set()
for tc in paged("dataQuality/testCases"):
    m = re.match(r"<#E::table::(.+?)(?:::columns::.+)?>$", tc.get("entityLink", ""))
    if m:
        covered.add(m.group(1))

uncovered = sorted(set(tables) - covered)
print(f"テーブル総数 {len(tables)} / テストあり {len(covered & set(tables))} / テストなし {len(uncovered)}")
print(f"カバレッジ {100 * len(covered & set(tables)) / max(len(tables), 1):.2f}%\n")

by_service = {}
for fqn in uncovered:
    by_service.setdefault(fqn.split(".")[0], []).append(fqn)
for svc, items in sorted(by_service.items()):
    print(f"[{svc}] {len(items)} 件")
    for fqn in items:
        print("   ", fqn[len(svc) + 1:])
