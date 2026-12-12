#!/usr/bin/env python3
"""OpenMetadata: データコントラクトに semantics ルール (メタデータ検査) を追加する。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-add-contract-semantics.py [data-product-name]           # dry-run
  python3 script/openmetadata-add-contract-semantics.py [data-product-name] --apply   # 適用

semantics だけを JSON Patch で書き換える。sla / termsOfUse / security には触れない。
semantics は「データプロダクト自体のメタデータ」に対する JSON Logic で評価される
(テーブルの列は参照できない)。既に同名のルールがあれば追加しない。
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

RULES = [
    ("owner-is-set", "オーナーが設定されている",
     "データプロダクトにオーナー (チームまたはユーザー) が設定されていること", {"!!": [{"var": "owners"}]}),
    ("description-is-set", "説明が設定されている",
     "データプロダクトに説明文が設定されていること", {"!!": [{"var": "description"}]}),
    ("domain-is-set", "ドメインが設定されている",
     "データプロダクトがドメインに所属していること", {"!!": [{"var": "domains"}]}),
]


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
existing = c.get("semantics") or []
names = {s.get("name") for s in existing}
new = [{"name": n, "description": f"{label}: {desc}", "rule": json.dumps(rule), "enabled": True}
       for n, label, desc, rule in RULES if n not in names]

print(f"コントラクト: {c['fullyQualifiedName']}  (既存 semantics {len(existing)} 件)")
for s in new:
    print(f"  追加: {s['name']:20s} {s['rule']}")
if not new:
    sys.exit("追加するルールはありません")

ops = [{"op": "add", "path": "/semantics", "value": existing + new}]
if not APPLY:
    print("\n(dry-run のため何も変更していません。適用するには --apply)")
    sys.exit(0)
if input("\n上記を適用します。yes と入力: ").strip() != "yes":
    sys.exit("中止しました")
res = call("PATCH", f"dataContracts/{c['id']}", ops, ctype="application/json-patch+json")
print("適用しました。semantics:", [s.get("name") for s in res.get("semantics", [])])
