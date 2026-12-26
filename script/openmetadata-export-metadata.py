"""OpenMetadata の用語集とデータ契約を、git に置くファイルへ書き出す (読み取り専用)。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-export-metadata.py ../datamesh-dataproducts/metadata

出力:
  <出力先>/glossaries/<用語集>.json   用語と、用語どうしの関係
  <出力先>/contracts/<プロダクト>.json  データ契約

何度実行しても同じ内容なら同じファイルになるように、ID、更新日時、版、実行結果は書かない。
個人の情報を git に入れないため、所有者はチームだけを残し、レビュー担当は書かない。
途中で取得に失敗した場合は、何も書かずに終わる。
"""
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

# 環境ごと・実行ごとに変わる項目と、利用者の情報
DROP = {
    "id", "href", "version", "updatedAt", "updatedBy", "changeDescription", "incrementalChangeDescription",
    "latestResult", "testSuite", "contractUpdates", "reviewers", "votes", "followers", "childrenCount",
    "usageCount", "createdAt", "createdBy", "impersonatedBy", "deleted", "email",
}


def clean(value):
    """DROP の項目と、チームでない参照 (利用者) を除く。"""
    if isinstance(value, dict):
        if value.get("type") == "team":  # 参照は名前だけ。説明には、クラスターごとの URL が入る
            return {"type": "team", "name": value.get("name")}
        return {k: clean(v) for k, v in value.items() if k not in DROP}
    if isinstance(value, list):
        return [clean(v) for v in value if not (isinstance(v, dict) and v.get("type") == "user")]
    return value


def pages(get, path, **params):
    """一覧を最後まで取る。"""
    after = None
    while True:
        page = get(path, **params, limit=100, **({"after": after} if after else {}))
        yield from page.get("data", [])
        after = page.get("paging", {}).get("after")
        if not after:
            return


def collect(get):
    """{相対パス: 内容} を作る。get は 404 で None を返し、ほかの失敗は例外にする。"""
    files = {}

    def add(kind, name, content):
        safe = re.sub(r"[^\w.-]", "_", name)
        files[f"{kind}/{safe}.json"] = json.dumps(content, ensure_ascii=False, indent=2, sort_keys=True) + "\n"

    for g in pages(get, "glossaries", fields="owners,tags"):
        terms = pages(get, "glossaryTerms", glossary=g["id"], fields="relatedTerms,owners,tags")
        terms = sorted((clean(t) for t in terms), key=lambda t: t.get("fullyQualifiedName", t["name"]))
        add("glossaries", g["name"], {"glossary": clean(g), "terms": terms})
    for dp in pages(get, "dataProducts"):
        contract = get("dataContracts/entity", entityId=dp["id"], entityType="dataProduct", fields="*")
        if contract:
            add("contracts", dp["name"], clean(contract))
    return files


def http_get(host, token):
    def get(path, **params):
        url = f"{host}/api/v1/{path}?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code == 404 and path == "dataContracts/entity":
                return None
            sys.exit(f"取得に失敗しました: {path} (HTTP {e.code})")

    return get


def main(argv):
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if len(argv) != 2 or not host or not token:
        sys.exit("使い方: OM_HOST と OM_TOKEN を設定して、python3 openmetadata-export-metadata.py <出力先>")
    files = collect(http_get(host, token))
    out = Path(argv[1])
    for name, text in sorted(files.items()):
        (out / name).parent.mkdir(parents=True, exist_ok=True)
        (out / name).write_text(text, encoding="utf-8")
        print(out / name)
    # 消えたものは、知らせるだけで消さない
    for old in sorted(out.glob("*/*.json")):
        if str(old.relative_to(out)) not in files:
            print(f"OpenMetadata に無いファイル: {old}")
    print(f"{len(files)} 件を書き出しました")


if __name__ == "__main__":
    main(sys.argv)
