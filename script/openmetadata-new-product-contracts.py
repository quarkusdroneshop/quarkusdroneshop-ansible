#!/usr/bin/env python3
"""工場デモで増えたデータプロダクトの契約を、ODCS 3.1.0 (JSON) のファイルにする。OpenMetadata には接続しない。

  python3 script/openmetadata-new-product-contracts.py <出力先のディレクトリ>

項目は各アプリの Avro から、鮮度・品質の条件は request.md から作る。
出力した <名前>.odcs.json を、OpenMetadata のデータ契約の取り込みで読み込む。
品質の条件は文章 (type: text) で、OpenMetadata は検査しない。各アプリ (発行側) のテストが、
発行するメッセージで確かめる。条件を変えるときは、そのアプリのテストも直す。
"""
import json
import sys
from pathlib import Path

WORKSPACE = Path(__file__).resolve().parents[2]
NAMESPACE = "quarkusdroneshop"

# 名前: (アプリ, ドメイン, キー, 鮮度の秒, 説明, 品質の条件)
PRODUCTS = {
    "delivery-estimate": ("production-control", "ProductionControl", ["whiteQty", "redQty"], 5, "白と赤の数の組み合わせごとの納期見込み",
                          ["数量は 0 以上", "expiresAt は calculatedAt より後", "acceptable が true なら earliestDueAt がある"]),
    "production-plan": ("production-control", "ProductionControl", ["workOrderId"], 5, "指図ごとの生産計画",
                        ["plannedEndAt は plannedStartAt 以降", "attempt は 1 以上"]),
    "production-result": ("production-control", "ProductionControl", ["workOrderId"], 5, "指図ごとの生産実績",
                          ["goodQty と defectQty は 0 以上"]),
    "parts-catalog": ("production-control", "ProductionControl", ["partId"], None, "部品と組み合わせの条件",
                      ["price と extraSeconds は 0 以上"]),
    "process-progress": ("factory", "Manufacturing", ["workOrderId"], 5, "工程の開始・完了・失敗",
                         ["phase は開始・完了・失敗のいずれか"]),
    "equipment-status": ("factory", "Manufacturing", ["equipmentId"], 5, "設備の状態", []),
    "warehouse-stock": ("factory", "Manufacturing", ["slot"], 5, "倉庫の棚ごとの在庫 (空きは color が null)", []),
    "parts-stock": ("inventory", "InventoryManagement", ["partId"], 5, "オプション部品の在庫",
                    ["quantity と restockSeconds は 0 以上"]),
    "order-tracking": ("counter", "受注", ["orderId"], 5, "注文ごとの工程と配送の状況", []),
}
TYPES = {"string": "string", "boolean": "boolean", "int": "integer", "long": "integer",
         "float": "number", "double": "number", "bytes": "number"}


def prop(name, avro):
    """Avro の型 → ODCS の項目。null を許すものは required にしない。"""
    required = True
    if isinstance(avro, list):
        required = "null" not in avro
        avro = next(t for t in avro if t != "null")
    out = {"name": name, "required": required}
    if isinstance(avro, str):
        out["logicalType"] = TYPES[avro]
    elif avro.get("logicalType", "").startswith("timestamp"):
        out["logicalType"] = "timestamp"
    elif avro.get("logicalType") == "decimal":
        out["logicalType"] = "number"
    elif avro["type"] == "array":
        out["logicalType"] = "array"
        out["items"] = prop("item", avro["items"])
    elif avro["type"] == "record":
        out["logicalType"] = "object"
        out["properties"] = [prop(f["name"], f["type"]) for f in avro["fields"]]
    elif avro["type"] == "map":
        out["logicalType"] = "object"
    else:
        out["logicalType"] = TYPES.get(avro["type"], "string")
    return out


def contract(name, workspace=WORKSPACE):
    app, domain, keys, seconds, description, rules = PRODUCTS[name]
    topic = f"dataproduct-{name}"
    avsc = next((workspace / f"quarkusdroneshop-{app}" / "src" / "main").rglob(f"{topic}.avsc"))
    schema = json.loads(avsc.read_text(encoding="utf-8"))
    properties = [prop(f["name"], f["type"]) for f in schema["fields"]]
    for p in properties:
        if p["name"] in keys:
            p["primaryKey"] = True
            p["primaryKeyPosition"] = keys.index(p["name"]) + 1
    quality = [{"type": "text", "description": f"{r} (発行側 {app} のテストで確認)"} for r in [f"キー ({', '.join(keys)}) が欠けていない", *rules]]
    out = {
        "apiVersion": "v3.1.0", "kind": "DataContract", "id": f"{NAMESPACE}-{name}", "name": name,
        "version": "1.0.0", "status": "draft", "domain": domain,
        "description": {"purpose": description,
                        "usage": "利用するドメインと目的は、所有ドメインが利用申請で決める【仮】",
                        "limitations": "互換性のない変更は、版を上げて別のトピックで並行して公開する"},
        "team": {"name": domain, "members": []},
        "schema": [{"name": topic, "physicalName": topic, "logicalType": "object",
                    "properties": properties, "quality": quality}],
    }
    if seconds:
        out["slaProperties"] = [{"property": "latency", "value": seconds, "unit": "s"}]
    return out


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    dest = Path(sys.argv[1])
    dest.mkdir(parents=True, exist_ok=True)
    for name in PRODUCTS:
        path = dest / f"{name}.odcs.json"
        path.write_text(json.dumps(contract(name), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(path)


if __name__ == "__main__":
    main()
