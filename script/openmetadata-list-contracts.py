#!/usr/bin/env python3
"""OpenMetadata: 全データプロダクトのコントラクトの有無と中身の概要を一覧する (読み取り専用)。

  export OM_HOST=...; read -s OM_TOKEN; export OM_TOKEN
  python3 script/openmetadata-list-contracts.py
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


def get(path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {"_error": e.code}


dps = get("dataProducts", limit=100, fields="owners,domains").get("data", [])
print(f"{'データプロダクト':34s} {'所有':8s} {'契約':4s} {'sem':>3s} {'pol':>3s} {'分類':10s} sla terms 最新結果")
for dp in dps:
    owners = ",".join(o.get("name", "?") for o in dp.get("owners", [])) or "-"
    c = get("dataContracts/entity", entityId=dp["id"], entityType="dataProduct")
    if "_error" in c:
        print(f"{dp['name']:34s} {owners:8s} なし  (HTTP {c['_error']})")
        continue
    sec = c.get("security") or {}
    print(f"{dp['name']:34s} {owners:8s} あり {len(c.get('semantics') or []):3d} "
          f"{len(sec.get('policies') or []):3d} {str(sec.get('dataClassification') or '-'):10s} "
          f"{'o' if c.get('sla') else '-':3s} {'o' if c.get('termsOfUse') else '-':5s} "
          f"{(c.get('latestResult') or {}).get('status', '-')}")
