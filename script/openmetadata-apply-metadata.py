"""git の用語集とデータ契約 (正) と OpenMetadata の違いを表示し、--apply で git の内容を反映する。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-apply-metadata.py ../datamesh-dataproducts/metadata            # 違いの表示だけ
  python3 script/openmetadata-apply-metadata.py ../datamesh-dataproducts/metadata --apply    # 反映 (yes の入力を求める)

反映するもの: 無い用語集・用語・関係・契約の作成と、説明などの違いの上書き。
反映しないもの (表示だけ): 削除、OpenMetadata にだけあるもの、所有者とタグ、無いデータプロダクトの契約。
"""
import importlib.util
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

_spec = importlib.util.spec_from_file_location("om_export", Path(__file__).with_name("openmetadata-export-metadata.py"))
export = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(export)

GLOSSARY_FIELDS = ("displayName", "description", "mutuallyExclusive")
TERM_FIELDS = ("displayName", "description", "synonyms", "mutuallyExclusive", "references")
CONTRACT_FIELDS = ("displayName", "description", "sla", "termsOfUse", "security", "semantics")
REPORT_ONLY = ("owners", "tags")


def quote(text):
    return urllib.parse.quote(text, safe="")


def read_files(folder):
    return {str(p.relative_to(folder)): json.loads(p.read_text(encoding="utf-8")) for p in sorted(Path(folder).glob("*/*.json"))}


def relations(term):
    return {(r["term"]["fullyQualifiedName"], r.get("relationType", "relatedTo")) for r in term.get("relatedTerms") or []}


def changed(want, have, fields):
    return [f for f in fields if want.get(f) not in (None, [], "") and want.get(f) != have.get(f)]


def patch(fields, want):
    return [{"op": "add", "path": f"/{f}", "value": want[f]} for f in fields]


def plan(git, live):
    """(反映する操作, 表示だけの違い) を返す。操作は (説明, 種類, 引数)。"""
    ops, notes, links, linked = [], [], [], set()
    for name, want in git.items():
        have = live.get(name)
        if name.startswith("glossaries/"):
            g = want["glossary"]
            if not have:
                ops.append((f"用語集 {g['name']} を作成", "glossary", g))
            elif fields := changed(g, have["glossary"], GLOSSARY_FIELDS):
                ops.append((f"用語集 {g['name']} の {', '.join(fields)} を上書き", "patch-glossary", (g["name"], patch(fields, g))))
            terms = {t["fullyQualifiedName"]: t for t in (have or {}).get("terms", [])}
            # 親を先に作る
            for t in sorted(want["terms"], key=lambda t: t["fullyQualifiedName"].count(".")):
                fqn = t["fullyQualifiedName"]
                current = terms.get(fqn)
                if not current:
                    ops.append((f"用語 {fqn} を作成", "term", (g["name"], t)))
                else:
                    if fields := changed(t, current, TERM_FIELDS):
                        ops.append((f"用語 {fqn} の {', '.join(fields)} を上書き", "patch-term", (fqn, patch(fields, t))))
                    notes += [f"用語 {fqn} の {f} が違います" for f in changed(t, current, REPORT_ONLY)]
                for target, kind in sorted(relations(t) - relations(current or {})):
                    # 関係は両側に現れるので、1 組に 1 回だけ作る
                    if frozenset((fqn, target)) not in linked:
                        linked.add(frozenset((fqn, target)))
                        links.append((f"関係 {fqn} -{kind}-> {target}", "relation", (fqn, target, kind)))
        else:
            product = name.split("/", 1)[1][:-len(".json")]
            if not have:
                ops.append((f"契約 {product} を作成", "contract", (product, want)))
                continue
            if fields := changed(want, have, CONTRACT_FIELDS):
                ops.append((f"契約 {product} の {', '.join(fields)} を上書き", "patch-contract", (product, patch(fields, want))))
            notes += [f"契約 {product} の {f} が違います" for f in changed(want, have, REPORT_ONLY)]
    notes += [f"OpenMetadata にだけあります: {name}" for name in live if name not in git]
    for name, want in git.items():
        if name.startswith("glossaries/") and name in live:
            known = {t["fullyQualifiedName"] for t in want["terms"]}
            notes += [f"OpenMetadata にだけある用語: {t['fullyQualifiedName']}"
                      for t in live[name]["terms"] if t["fullyQualifiedName"] not in known]
    return ops + links, notes


def apply_one(call, kind, args):
    patch_type = "application/json-patch+json"
    if kind == "glossary":
        call("POST", "glossaries", {k: args[k] for k in ("name", *GLOSSARY_FIELDS) if k in args})
    elif kind == "term":
        glossary, t = args
        body = {k: t[k] for k in ("name", *TERM_FIELDS) if k in t}
        parent = t["fullyQualifiedName"].rsplit(".", 1)[0]
        if parent != glossary:
            body["parent"] = parent
        call("POST", "glossaryTerms", dict(body, glossary=glossary))
    elif kind in ("patch-glossary", "patch-term"):
        name, ops = args
        path = "glossaries" if kind == "patch-glossary" else "glossaryTerms"
        current = call("GET", f"{path}/name/{quote(name)}")
        call("PATCH", f"{path}/{current['id']}", ops, patch_type)
    elif kind == "relation":
        source, target, relation = args
        a, b = (call("GET", f"glossaryTerms/name/{quote(n)}") for n in (source, target))
        call("POST", f"glossaryTerms/{a['id']}/relations",
             {"term": {"id": b["id"], "type": "glossaryTerm"}, "relationType": relation})
    else:
        product, value = args
        dp = call("GET", f"dataProducts/name/{quote(product)}")
        if kind == "contract":
            body = {k: value[k] for k in ("name", *CONTRACT_FIELDS) if k in value}
            call("POST", "dataContracts", dict(body, entity={"id": dp["id"], "type": "dataProduct"}))
        else:
            current = call("GET", f"dataContracts/entity?entityId={dp['id']}&entityType=dataProduct")
            call("PATCH", f"dataContracts/{current['id']}", value, patch_type)


class Failed(Exception):
    pass


def http_call(host, token):
    def call(method, path, body=None, ctype="application/json"):
        req = urllib.request.Request(f"{host}/api/v1/{path}", method=method,
                                     data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            raise Failed(f"HTTP {e.code} {e.read().decode(errors='replace')[:200]}") from None

    return call


def main(argv):
    args = [a for a in argv[1:] if a != "--apply"]
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if len(args) != 1 or not host or not token:
        sys.exit("使い方: OM_HOST と OM_TOKEN を設定して、python3 openmetadata-apply-metadata.py <metadata> [--apply]")
    git = read_files(args[0])
    if not git:
        sys.exit(f"ファイルがありません: {args[0]}")
    live = {name: json.loads(text) for name, text in export.collect(export.http_get(host, token)).items()}
    ops, notes = plan(git, live)
    for note in notes:
        print(f"  表示だけ  {note}")
    for label, _, _ in ops:
        print(f"  反映対象  {label}")
    print(f"反映対象 {len(ops)} 件、表示だけ {len(notes)} 件")
    if "--apply" not in argv or not ops:
        return
    if input(f"{host} に {len(ops)} 件を反映します。yes と入力: ").strip() != "yes":
        sys.exit("中止しました")
    call, failed = http_call(host, token), 0
    for label, kind, params in ops:
        try:
            apply_one(call, kind, params)
            print(f"  OK  {label}")
        except Failed as error:
            failed += 1
            print(f"  NG  {label}: {error}")
    if failed:
        sys.exit(f"{failed} 件が失敗しました")


if __name__ == "__main__":
    main(sys.argv)
