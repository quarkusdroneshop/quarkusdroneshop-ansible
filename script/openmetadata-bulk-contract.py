#!/usr/bin/env python3
"""OpenMetadata: 全データプロダクトのコントラクトに semantics と security.policies を一括追加する。

  export OM_HOST=...; read -s OM_TOKEN; export OM_TOKEN
  python3 script/openmetadata-bulk-contract.py            # dry-run
  python3 script/openmetadata-bulk-contract.py --apply    # 適用 (yes の入力を求める)

- semantics: owner-is-set / description-is-set / domain-is-set (無いものだけ追加)
- security.policies: identities = 所有チーム。分類が CONFIDENTIAL なら confidential-restricted、
  それ以外は internal-read-only。同名の accessPolicy があれば追加しない。
- sla / termsOfUse / dataClassification には触れない。コントラクトが無いプロダクトは飛ばす。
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
APPLY = "--apply" in sys.argv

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
        return {"_error": f"HTTP {e.code}: {e.read().decode(errors='replace')[:300]}"}


plan = []
for dp in call("GET", "dataProducts", params={"limit": 100, "fields": "owners"}).get("data", []):
    c = call("GET", "dataContracts/entity", params={"entityId": dp["id"], "entityType": "dataProduct"})
    if "_error" in c:
        print(f"SKIP {dp['name']}: コントラクトなし ({c['_error'][:40]})")
        continue
    owners = [o["name"] for o in dp.get("owners", []) if o.get("name")]
    sec = c.get("security") or {}
    sems = c.get("semantics") or []
    pols = sec.get("policies") or []
    new_sems = [{"name": n, "description": f"{label}: {desc}", "rule": json.dumps(rule), "enabled": True}
                for n, label, desc, rule in RULES if n not in {s.get("name") for s in sems}]
    pname = "confidential-restricted" if sec.get("dataClassification") == "CONFIDENTIAL" else "internal-read-only"
    new_pol = None
    if owners and pname not in {p.get("accessPolicy") for p in pols}:
        new_pol = {"accessPolicy": pname, "identities": owners}
    ops = []
    if new_sems:
        ops.append({"op": "add", "path": "/semantics", "value": sems + new_sems})
    if new_pol:
        if c.get("security") is not None:
            ops.append({"op": "add", "path": "/security/policies", "value": pols + [new_pol]})
        else:
            ops.append({"op": "add", "path": "/security", "value": {"policies": [new_pol]}})
    print(f"{dp['name']:34s} semantics +{len(new_sems)}  policy {json.dumps(new_pol, ensure_ascii=False) if new_pol else '追加なし'}")
    if ops:
        plan.append((dp["name"], c["id"], ops))

if not plan:
    sys.exit("\n追加する内容はありません")
if not APPLY:
    print(f"\n(dry-run: {len(plan)} 件が対象。何も変更していません。適用するには --apply)")
    sys.exit(0)
if input(f"\n{len(plan)} 件のコントラクトを更新します。yes と入力: ").strip() != "yes":
    sys.exit("中止しました")
for name, cid, ops in plan:
    r = call("PATCH", f"dataContracts/{cid}", ops, ctype="application/json-patch+json")
    print(f"  {'NG ' + r['_error'] if '_error' in r else 'OK'}  {name}")
