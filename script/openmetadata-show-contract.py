#!/usr/bin/env python3
"""OpenMetadata: データプロダクトのデータコントラクトを表示する (読み取り専用)。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-show-contract.py [data-product-name]

GET のみ。何も作成・変更しない。トークン値は表示しない。
"""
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
NAME = sys.argv[1] if len(sys.argv) > 1 else "assembly-lead-time-qdca10"


def get(path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {"_error": f"HTTP {e.code}: {url}\n{e.read().decode(errors='replace')[:400]}"}


dp = get(f"dataProducts/name/{urllib.parse.quote(NAME)}", fields="assets,domains,owners")
if "_error" in dp:
    sys.exit(dp["_error"])
print(f"データプロダクト: {dp.get('fullyQualifiedName')}  id={dp['id']}")
print("assets:", [a.get("fullyQualifiedName") for a in dp.get("assets", [])])

res = get(f"dataContracts/entity", entityId=dp["id"], entityType="dataProduct")
if "_error" in res:
    print("\n[entity 検索]", res["_error"])
    res = get("dataContracts", limit=100)
    print("\n[全コントラクト一覧]")
    for c in res.get("data", []):
        print(" -", c.get("fullyQualifiedName"), c.get("entity", {}).get("fullyQualifiedName"))
else:
    print("\n=== 現在のコントラクト ===")
    print(json.dumps(res, ensure_ascii=False, indent=2)[:6000])
