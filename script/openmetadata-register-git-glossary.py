#!/usr/bin/env python3
"""delivery-performance と order-tracking の用語と関係を登録して、データプロダクトとトピックに紐付ける。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-register-git-glossary.py            # 計画の表示 (何も変えない)
  python3 script/openmetadata-register-git-glossary.py --apply    # 登録 (yes の入力を求める)

先に openmetadata-register-git-products.py で、データプロダクトとトピックを登録しておくこと。
登録の手順 (下書きの承認、すでにあるものは変えない) は openmetadata-register-factory-glossary.py と同じ。
意味の広すぎる名前 (item、stage、lines など) は用語にしない。
"""
import importlib.util
from pathlib import Path

HERE = Path(__file__).resolve().parent
# すでに用語集にある用語のうち、意味が同じもの。データプロダクトにだけ紐付ける
EXISTING = {"delivery-performance": ["orderId", "lineItemId", "simulated"], "order-tracking": ["orderId"]}


def load():
    spec = importlib.util.spec_from_file_location("glossary", HERE / "openmetadata-register-factory-glossary.py")
    g = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(g)
    g.CONCEPTS = {
        "DeliveryPerformance": ("納期遵守", "delivery-performance", "回答した納期と実際の完了の差と、工程ごとの所要時間。明細ごとに持つ。"),
        "OrderTracking": ("注文追跡", "order-tracking", "注文の今の段階、納期の見込み、配送の状態。counter が公開する。"),
    }
    g.EXTRA_CONCEPTS = {}
    g.FIELDS = {
        "deliveryOption": ("配送の指定", "注文の受け取り方の指定。", ["DeliveryPerformance"]),
        "promisedDueAt": ("回答納期", "注文のときに回答した納期。", ["DeliveryPerformance"]),
        "delaySeconds": ("遅れの秒数", "回答納期と実際の完了の差 (秒)。", ["DeliveryPerformance"]),
        "processSeconds": ("工程の所要時間", "工程ごとにかかった秒数。", ["DeliveryPerformance"]),
        "estimatedDueAt": ("納期の見込み時刻", "受けた注文の、今の納期の見込み。", ["OrderTracking"]),
        "deliveryStatus": ("配送の状態", "注文の配送がどこまで進んだか。", ["OrderTracking"]),
    }
    g.RELATIONS = [
        ("DeliveryEstimate", "usedToCalculate", "DeliveryPerformance"),
        ("ProductionResult", "usedToCalculate", "DeliveryPerformance"),
        ("ProcessProgress", "usedToCalculate", "DeliveryPerformance"),
        ("OrderTracking", "relatedTo", "orderId"),
    ]
    g.SERVICE_OF = {"delivery-performance": "kafka-bsite", "order-tracking": "kafka-asite"}
    base = g.links
    g.links = lambda: base() + [(t, p, "dataProduct") for p, terms in EXISTING.items() for t in terms]
    return g


if __name__ == "__main__":
    load().main()
