#!/usr/bin/env python3
"""OpenMetadata: A サイトの空テーブル (qdca10_lead_time / qdca10pro_lead_time) 向けテスト 10 件を削除する。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-delete-asite-qdca10-tests.py            # ドライラン (対象の表示のみ)
  python3 script/openmetadata-delete-asite-qdca10-tests.py --apply    # 確認 (yes) のあと削除

A サイトの Trino テーブルは空で、not-null 等のテストは「行が無いので合格」になるだけで検査になっていない。
対象は下の名前 10 件のみ。テストケースの FQN が dataproducts-trino-asite. で始まるものに限定し、
C サイトの csite-qdca10* 等には触れない。削除は論理削除 (hardDelete=false)。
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

SERVICE_PREFIX = "dataproducts-trino-asite."
NAMES = {f"{line}-{suffix}"
         for line in ("qdca10", "qdca10pro")
         for suffix in ("fulfilled-after-placed", "fulfilled-at-not-null", "item-id-not-null",
                        "lead-time-positive", "order-id-not-null")}


def call(method, path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, method=method, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:300]}


ap = argparse.ArgumentParser()
ap.add_argument("--apply", action="store_true", help="実際に削除する (既定はドライラン)")
args = ap.parse_args()

found, after = [], None
while True:
    q = {"limit": 100}
    if after:
        q["after"] = after
    code, page = call("GET", "dataQuality/testCases", **q)
    if code != 200:
        sys.exit(f"取得失敗 HTTP {code}: {page.get('error', '')}")
    for tc in page.get("data", []):
        if tc["name"] in NAMES and tc["fullyQualifiedName"].startswith(SERVICE_PREFIX):
            found.append(tc)
    after = (page.get("paging") or {}).get("after")
    if not after:
        break

found.sort(key=lambda t: t["name"])
print(f"対象 {len(found)} 件 (想定 {len(NAMES)} 件)\n")
for tc in found:
    print(f"  {tc['name']:<34} {tc['fullyQualifiedName']}")
missing = NAMES - {t["name"] for t in found}
for n in sorted(missing):
    print(f"  (見つからない) {n}")

if not found:
    sys.exit("\n削除対象がありません")
if not args.apply:
    print("\nドライランです。削除するには --apply を付けてください。")
    sys.exit(0)

if input(f"\n上の {len(found)} 件を削除します (論理削除)。続けますか? (yes/no): ").strip() != "yes":
    sys.exit("中止しました")

ok = 0
for tc in found:
    code, res = call("DELETE", f"dataQuality/testCases/{tc['id']}", hardDelete="false")
    print(f"  {tc['name']}: HTTP {code}" + ("" if code < 300 else f" {res.get('error', '')}"))
    ok += code < 300
print(f"\n削除: {ok}/{len(found)} 件")
sys.exit(0 if ok == len(found) else 1)
