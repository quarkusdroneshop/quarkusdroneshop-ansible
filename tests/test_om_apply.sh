#!/usr/bin/env bash
# openmetadata-apply-metadata.py: git との違いから作る操作を確かめる (OpenMetadata には接続しない)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT/script/openmetadata-apply-metadata.py" <<'PY'
import copy, importlib.util, sys
spec = importlib.util.spec_from_file_location("a", sys.argv[1]); a = importlib.util.module_from_spec(spec); spec.loader.exec_module(a)
rel = lambda fqn: [{"term": {"fullyQualifiedName": fqn}, "relationType": "relatedTo"}]
git = {"glossaries/G.json": {"glossary": {"name": "G", "description": "d"}, "terms": [
          {"name": "a", "fullyQualifiedName": "G.a", "description": "new", "relatedTerms": rel("G.b")},
          {"name": "b", "fullyQualifiedName": "G.b", "description": "b", "relatedTerms": rel("G.a")}]},
       "contracts/p.json": {"name": "c", "sla": {"x": 2}}}
assert a.plan(git, copy.deepcopy(git)) == ([], []), "同じなら何もしない"
live = copy.deepcopy(git)
live["glossaries/G.json"]["terms"] = [{"name": "a", "fullyQualifiedName": "G.a", "description": "old"},
                                      {"name": "z", "fullyQualifiedName": "G.z"}]
live["contracts/p.json"]["sla"] = {"x": 1}
ops, notes = a.plan(git, live)
assert [o[1] for o in ops] == ["patch-term", "term", "patch-contract", "relation"], ops
assert ops[-1][2] == ("G.a", "G.b", "relatedTo"), "関係は 1 組に 1 回"
assert notes == ["OpenMetadata にだけある用語: G.z"], notes
sent = []
def call(method, path, body=None, ctype=None):
    sent.append((method, path, body)); return {"id": "i"}
for _, kind, params in ops:
    a.apply_one(call, kind, params)
assert not [s for s in sent if s[0] == "DELETE"]
assert [s[1] for s in sent if s[0] != "GET"] == ["glossaryTerms/i", "glossaryTerms", "dataContracts/i", "glossaryTerms/i/relations"], sent
print("ok=1 ng=0")
PY
