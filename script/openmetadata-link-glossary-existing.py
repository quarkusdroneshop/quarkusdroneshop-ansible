#!/usr/bin/env python3
"""元からあるデータプロダクト (customer-360 など) に、用語集の用語を紐付ける。

  export OM_HOST=https://...; read -rs "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-link-glossary-existing.py            # 計画の表示 (何も変えない)
  python3 script/openmetadata-link-glossary-existing.py --apply    # 紐付け (yes の入力を求める)

用語は、すでに用語集 (QuarkusDroneShopGlossary) にあるものだけを使う。新しい用語は作らない。
紐付けは、データプロダクトのタグへ直接書き、書いたあとに読み直して確かめる。すでに付いているものは、そのまま。何度実行してもよい。
対応は LINKS にある。用語の説明と、各データプロダクトの出力・スキーマに合わせた。足したいものは、ここに書き足す。
"""
import importlib.util
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("products", HERE / "openmetadata-register-factory-products.py")
products = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(products)
quote = products.quote

GLOSSARY = os.environ.get("OM_GLOSSARY", "QuarkusDroneShopGlossary")

# データプロダクト: [用語名, ...]
LINKS = {
    "order-events": ["OrderEvents", "LineItemStatus"],
    "sales-trends": ["SalesTrends5m", "SalesTrendsDaily"],
    "lead-time-qdca10": ["AssemblyLeadTime", "AssemblyLeadTimeQDCA10"],
    "lead-time-qdca10pro": ["AssemblyLeadTime", "AssemblyLeadTimeQDCA10Pro"],
    "customer-360": ["Customer360"],
    "component-stock": ["ComponentStockCurrent", "ComponentStockQuantity"],
    "inventory-analytics": ["InventoryTurnover", "StockoutRisk"],
    "assembly-line-qdca10": ["QDCA10", "TicketUp", "ComponentStockDecrement"],
    "assembly-line-qdca10pro": ["QDCA10Pro", "TicketUp", "ComponentStockDecrement"],
    "assembly-order-work": ["AssemblyOrderWork", "AssemblyDispatch", "OrderTicket"],
}


def run(call, apply):
    done = 0
    terms = {}
    for product, names in LINKS.items():
        dp = call("GET", f"dataProducts/name/{quote(product)}", params={"fields": "tags"}, missing_ok=True)
        if not dp:
            print(f"  とばす    {product} (データプロダクトがありません)")
            continue
        have = {t.get("tagFQN") for t in dp.get("tags") or []}
        for name in names:
            fqn = f"{GLOSSARY}.{name}"
            if name not in terms:
                terms[name] = call("GET", f"glossaryTerms/name/{quote(fqn)}", missing_ok=True)
            if not terms[name]:
                print(f"  とばす    {name} → {product} (用語がありません)")
                continue
            if fqn in have:
                print(f"  ある      {name} → {product}")
                continue
            done += 1
            print(f"  {'紐付け' if apply else '紐付け予定'}  {name} → {product}")
            if not apply:
                continue
            tag = {"tagFQN": fqn, "source": "Glossary", "labelType": "Manual", "state": "Confirmed"}
            cur = call("GET", f"dataProducts/{dp['id']}", params={"fields": "tags"})
            tags = cur.get("tags") or []
            op = [{"op": "add", "path": "/tags/-", "value": tag}] if tags else [{"op": "add", "path": "/tags", "value": [tag]}]
            call("PATCH", f"dataProducts/{dp['id']}", op)
            after = call("GET", f"dataProducts/{dp['id']}", params={"fields": "tags"})
            if not any(t.get("tagFQN") == fqn for t in after.get("tags") or []):
                sys.exit(f"紐付けを書いたのに、タグに載っていません: {product} ← {name}")
            have.add(fqn)
    return done


def main():
    apply = "--apply" in sys.argv
    host, token = os.environ.get("OM_HOST", ""), os.environ.get("OM_TOKEN", "")
    if not host or not token:
        sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")
    call = products.Client(host, token)
    if apply and input(f"{host} に紐付けます。よければ yes: ").strip() != "yes":
        sys.exit("中止しました")
    n = run(call, apply)
    print(f"\n{'紐付けた数' if apply else '紐付け予定の数'}: {n}" + ("" if apply else " (--apply で紐付けます)"))


if __name__ == "__main__":
    main()
