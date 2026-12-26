"""データプロダクト 1 つと、その中のトピックを、別のドメインに移す (既定は表示だけ)。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-move-domain.py parts-stock InventoryManagement            # 手順の表示だけ
  python3 script/openmetadata-move-domain.py parts-stock InventoryManagement --apply    # 実行 (yes の入力を求める)

データプロダクトの資産は同じドメインにある必要があるので、いったん外してから移し、付け直す。
途中で失敗した場合は、そのまま同じコマンドをもう一度実行する。
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request


def move(call, name, domain, apply):
    """call(method, path, body=None, ctype=None)。行った (行う予定の) 操作の一覧を返す。"""
    q = urllib.parse.quote(name, safe="")
    dp = call("GET", f"dataProducts/name/{q}?fields=domains")
    target = call("GET", f"domains/name/{urllib.parse.quote(domain, safe='')}")
    assets = [a for a in call("GET", f"dataProducts/name/{q}/assets?limit=100").get("data", [])]
    # 前の実行が途中で止まった場合に備えて、同じ名前のトピックも対象にする
    refs = [{"id": a["id"], "type": a["type"]} for a in assets]
    if not refs:
        found = call("GET", "search/query?index=topic_search_index&q=" + urllib.parse.quote(f"name:dataproduct-{name}")) or {}
        refs = [{"id": h["_source"]["id"], "type": "topic"} for h in found.get("hits", {}).get("hits", [])
                if h["_source"]["name"] == f"dataproduct-{name}"]
    moved = [d["name"] for d in dp.get("domains") or []] == [domain]
    steps = []
    if not moved:
        if assets:
            steps.append(("資産をいったん外す", ("PUT", f"dataProducts/{q}/assets/remove", {"assets": refs})))
        steps.append((f"データプロダクトを {domain} に移す",
                      ("PATCH", f"dataProducts/{dp['id']}", [{"op": "add", "path": "/domains",
                                                             "value": [{"id": target["id"], "type": "domain"}]}],
                       "application/json-patch+json")))
    if refs and (not moved or not assets):
        steps.append((f"トピックを {domain} に移す", ("PUT", f"domains/{urllib.parse.quote(domain, safe='')}/assets/add", {"assets": refs})))
        steps.append(("資産を付け直す", ("PUT", f"dataProducts/{q}/assets/add", {"assets": refs})))
    for label, request in steps:
        print(f"  {'実行' if apply else '予定'}  {label} ({len(refs)} 件の資産)")
        if apply:
            result = call(*request)
            # 一括の追加と削除は、失敗があっても 200 を返すことがある
            if (result or {}).get("status") in ("failure", "partialSuccess"):
                sys.exit(f"失敗しました: {json.dumps(result, ensure_ascii=False)[:300]}")
    return [label for label, _ in steps]


def main(argv):
    args = [a for a in argv[1:] if a != "--apply"]
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if len(args) != 2 or not host or not token:
        sys.exit("使い方: OM_HOST と OM_TOKEN を設定して、python3 openmetadata-move-domain.py <プロダクト> <ドメイン> [--apply]")

    def call(method, path, body=None, ctype="application/json"):
        req = urllib.request.Request(f"{host}/api/v1/{path}", method=method,
                                     data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            sys.exit(f"失敗しました: {method} {path} HTTP {e.code} {e.read().decode(errors='replace')[:300]}")

    apply = "--apply" in argv
    if apply and input(f"{host} の {args[0]} を {args[1]} に移します。yes と入力: ").strip() != "yes":
        sys.exit("中止しました")
    if not move(call, args[0], args[1], apply):
        print("移すものはありません")


if __name__ == "__main__":
    main(sys.argv)
