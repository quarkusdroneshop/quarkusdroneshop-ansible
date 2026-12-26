#!/usr/bin/env bash
# openmetadata-export-metadata.py: 偽の OpenMetadata で、書き出す内容を確かめる
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT/script/openmetadata-export-metadata.py" <<'PY'
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("x", sys.argv[1]); x = importlib.util.module_from_spec(spec); spec.loader.exec_module(x)

def get(path, **p):
    if path == "glossaries":
        return {"data": [{"id": "g1", "name": "Shop", "updatedAt": 1}], "paging": {}}
    if path == "glossaryTerms":
        if "after" not in p:
            return {"data": [{"id": "t2", "name": "b", "version": 0.2}], "paging": {"after": "n"}}
        return {"data": [{"id": "t1", "name": "a", "reviewers": [{"name": "someone"}],
                          "owners": [{"type": "user", "name": "someone"}, {"type": "team", "name": "sales"}]}], "paging": {}}
    if path == "dataProducts":
        return {"data": [{"id": "d1", "name": "order-events"}, {"id": "d2", "name": "no-contract"}], "paging": {}}
    return {"name": "c", "latestResult": {"status": "x"}, "sla": {"maxLatency": 1}, "createdBy": "someone"} if p["entityId"] == "d1" else None

f = x.collect(get)
assert sorted(f) == ["contracts/order-events.json", "glossaries/Shop.json"], sorted(f)
terms = json.loads(f["glossaries/Shop.json"])["terms"]
assert [t["name"] for t in terms] == ["a", "b"], "2 ページ目まで取り、名前順"
assert terms[0]["owners"] == [{"type": "team", "name": "sales"}]
assert "someone" not in "".join(f.values()) and '"id"' not in "".join(f.values())
assert json.loads(f["contracts/order-events.json"]) == {"name": "c", "sla": {"maxLatency": 1}}
print("ok=1 ng=0")
PY
