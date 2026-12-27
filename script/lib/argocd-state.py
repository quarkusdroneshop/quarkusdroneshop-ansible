#!/usr/bin/env python3
"""`oc get applications.argoproj.io -o json` を読み、Application ごとに「名前 ok|ng 説明」を 1 行ずつ出す。

ng: Sync の状態が Unknown (比較できない)、OutOfSync、health が Degraded / Missing。
古いリソースの削除 (prune) 待ちだけの OutOfSync は、ok にする。
"""
import json
import sys

for app in json.load(sys.stdin).get("items", []):
    status = app.get("status", {})
    sync = status.get("sync", {}).get("status", "Unknown")
    health = status.get("health", {}).get("status", "Unknown")
    out = [r for r in status.get("resources", []) if r.get("status") == "OutOfSync"]
    changed = [r for r in out if not r.get("requiresPruning")]
    errors = " ".join(c.get("message", "") for c in status.get("conditions", []) if c.get("type", "").endswith("Error"))
    notes = []
    if sync == "OutOfSync" and (changed or not out):
        notes.append("OutOfSync " + ",".join(f'{r.get("kind")}/{r.get("name")}' for r in changed[:3]))
    elif sync == "Unknown":
        notes.append("比較できません (Unknown)")
        if "parseableType" in errors:
            notes.append("application-controller の再起動で直ります")
    if health in ("Degraded", "Missing"):
        notes.append(health)
    name = app["metadata"]["name"]
    if notes:
        print(name, "ng", " ".join(n.strip() for n in notes))
    else:
        print(name, "ok", "削除待ちのリソースあり" if sync == "OutOfSync" else sync)
