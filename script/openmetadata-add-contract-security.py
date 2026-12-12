#!/usr/bin/env python3
"""OpenMetadata: データコントラクトの security.policies にアクセスポリシーを追加する。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-add-contract-security.py [data-product-name]           # dry-run
  python3 script/openmetadata-add-contract-security.py [data-product-name] --apply   # 適用

security.policies だけを JSON Patch で書き換える。dataClassification / sla / termsOfUse /
semantics には触れない。同じ accessPolicy が既にあれば追加しない。
security は「想定する利用者とポリシーの記録」であり、実際のアクセス制御は変えない。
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
args = [a for a in sys.argv[1:] if not a.startswith("--")]
APPLY = "--apply" in sys.argv
NAME = args[0] if args else "assembly-lead-time-qdca10"

POLICY = {"accessPolicy": "internal-read-only", "identities": ["Team B"]}


def call(method, path, body=None, params=None, ctype="application/json"):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": ctype})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"HTTP {e.code}: {method} {url}\n{e.read().decode(errors='replace')[:600]}")


dp = call("GET", f"dataProducts/name/{urllib.parse.quote(NAME)}")
c = call("GET", "dataContracts/entity", params={"entityId": dp["id"], "entityType": "dataProduct"})
sec = c.get("security") or {}
existing = sec.get("policies") or []
print(f"コントラクト: {c['fullyQualifiedName']}  分類={sec.get('dataClassification')}  既存 policies {len(existing)} 件")
if any(p.get("accessPolicy") == POLICY["accessPolicy"] for p in existing):
    sys.exit("同じ accessPolicy が既にあります。追加しません")
print("  追加:", json.dumps(POLICY, ensure_ascii=False))

# security が無いコントラクトでは /security ごと作る
if "security" in c and c["security"] is not None:
    ops = [{"op": "add", "path": "/security/policies", "value": existing + [POLICY]}]
else:
    ops = [{"op": "add", "path": "/security", "value": {"policies": [POLICY]}}]
if not APPLY:
    print("\n(dry-run のため何も変更していません。適用するには --apply)")
    sys.exit(0)
if input("\n上記を適用します。yes と入力: ").strip() != "yes":
    sys.exit("中止しました")
res = call("PATCH", f"dataContracts/{c['id']}", ops, ctype="application/json-patch+json")
print("適用しました。security:", json.dumps(res.get("security"), ensure_ascii=False))
