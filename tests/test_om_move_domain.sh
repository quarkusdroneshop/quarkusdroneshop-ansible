#!/usr/bin/env bash
# openmetadata-move-domain.py: 操作の順番を確かめる (OpenMetadata には接続しない)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 -B - "$ROOT/script/openmetadata-move-domain.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("m", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def fake(domain, assets):
    sent = []
    def call(method, path, body=None, ctype=None):
        if method != "GET":
            sent.append(path); return {"status": "success"}
        if "/assets" in path: return {"data": assets}
        if path.startswith("domains/"): return {"id": "D"}
        if path.startswith("search/"): return {"hits": {"hits": []}}
        return {"id": "P", "domains": [{"name": domain}]}
    return call, sent
topic = [{"id": "T", "type": "topic"}]
call, sent = fake("Old", topic)
m.move(call, "p", "New", False); assert sent == [], "表示だけでは何も送らない"
m.move(call, "p", "New", True)
assert sent == ["dataProducts/p/assets/remove", "dataProducts/P", "domains/New/assets/add", "dataProducts/p/assets/add"], sent
call, sent = fake("New", topic)
assert m.move(call, "p", "New", True) == [] and sent == []
print("ok=1 ng=0")
PY
