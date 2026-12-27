#!/usr/bin/env python3
"""工場デモの 8 つのデータプロダクトの用語と、用語どうしの関係 (オントロジー) を、OpenMetadata に登録する。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-register-factory-glossary.py            # 計画の表示 (何も変えない)
  python3 script/openmetadata-register-factory-glossary.py --apply    # 登録 (yes の入力を求める)

先に openmetadata-register-factory-products.py で、データプロダクトとトピックを登録しておくこと。
すでにある用語・関係は変えない。何度実行してもよい。
用語の方針は、既存の用語集と同じ: 意味の広すぎる名前 (name、price、status、state、version など) は用語にしない。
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

# 用語名: (表示名, データプロダクト, 説明)
CONCEPTS = {
    "DeliveryEstimate": ("納期見込み", "delivery-estimate", "白と赤の数の組み合わせごとの、受付の可否と納期の見込み。生産管理が公開し、注文画面が使う。"),
    "ProductionPlan": ("生産計画", "production-plan", "製造指図ごとの、開始と終了の予定。"),
    "ProductionResult": ("生産実績", "production-result", "製造指図ごとの、良品と不良の数、完了の時刻。"),
    "PartsCatalog": ("部品カタログ", "parts-catalog", "部品の一覧と、価格、追加の製造時間、組み合わせの条件。"),
    "PartsStock": ("部品在庫", "parts-stock", "部品ごとの在庫数と、補充にかかる時間。"),
    "ProcessProgress": ("工程進捗", "process-progress", "工場の工程 (出庫・搬送・加工・仕分け) の、開始・完了・失敗。"),
    "EquipmentStatus": ("設備状態", "equipment-status", "工場の設備ごとの状態とエラー。"),
    "WarehouseStock": ("倉庫在庫", "warehouse-stock", "倉庫の棚ごとの、置いてあるドローンの色。空きの棚は色がない。"),
}
# 用語名: (表示名, 説明, 属する概念)。WorkOrder は、複数のデータプロダクトが参照する概念
FIELDS = {
    "whiteQty": ("白の数", "注文に含む白のドローンの数。", ["DeliveryEstimate"]),
    "redQty": ("赤の数", "注文に含む赤のドローンの数。", ["DeliveryEstimate"]),
    "acceptable": ("受付可否", "この組み合わせの注文を受け付けられるか。", ["DeliveryEstimate"]),
    "earliestDueAt": ("最短納期", "受け付けた場合に、いちばん早く届けられる時刻。", ["DeliveryEstimate"]),
    "expressAvailable": ("特急の可否", "特急を選べるか。", ["DeliveryEstimate"]),
    "expressDueAt": ("特急の納期", "特急を選んだ場合の納期の見込み。", ["DeliveryEstimate"]),
    "expiresAt": ("見込みの有効期限", "この納期見込みを使ってよい期限。", ["DeliveryEstimate"]),
    "planVersion": ("計画の版", "納期見込みと生産計画の、もとになった計画の版。", ["DeliveryEstimate", "ProductionPlan"]),
    "workOrderId": ("製造指図 ID", "製造指図を一意に表す ID。", ["WorkOrder"]),
    "plannedStartAt": ("開始予定", "製造を始める予定の時刻。", ["ProductionPlan"]),
    "plannedEndAt": ("終了予定", "製造を終える予定の時刻。", ["ProductionPlan"]),
    "attempt": ("試行回数", "同じ指図を何回目に作っているか (作り直しで増える)。", ["ProductionPlan"]),
    "goodQty": ("良品数", "指図で作れた良品の数。", ["ProductionResult"]),
    "defectQty": ("不良数", "指図で出た不良の数。", ["ProductionResult"]),
    "completedAt": ("指図の完了時刻", "製造指図が終わった時刻。注文全体の完了時刻とは別。", ["ProductionResult"]),
    "reworkPlanned": ("作り直しの予定", "不良の分を作り直すか。", ["ProductionResult"]),
    "partId": ("部品 ID", "部品を一意に表す ID。", ["PartsCatalog", "PartsStock"]),
    "extraSeconds": ("追加の製造時間", "この部品を付けると延びる製造の秒数。", ["PartsCatalog"]),
    "restockSeconds": ("補充にかかる時間", "在庫がないときに、補充にかかる秒数。", ["PartsStock"]),
    "appliedWorkOrderIds": ("反映済みの指図", "在庫の引き落としを反映した製造指図の ID。二重に引かないために持つ。", ["PartsStock"]),
    "occurredAt": ("発生時刻", "工程や設備の出来事が起きた時刻。", ["ProcessProgress", "EquipmentStatus"]),
    "detectedColor": ("検出した色", "仕分けの工程で検出した色。仕分け以外では値がない。", ["ProcessProgress"]),
    "simulated": ("模擬データ", "実機でなく、模擬工場が作った出来事か。", ["ProcessProgress"]),
    "equipmentId": ("設備 ID", "工場の設備を表す ID。", ["EquipmentStatus"]),
    "errorCode": ("エラーコード", "設備のエラーの種類。正常なら値がない。", ["EquipmentStatus"]),
    "slot": ("棚の位置", "倉庫の棚の位置。", ["WarehouseStock"]),
}
EXTRA_CONCEPTS = {"WorkOrder": ("製造指図", "生産管理が工場に出す、製造の指示。")}
# (元, 関係, 相手)。「元は相手の一部 (partOf)」のように読む。相手がまだ無い既存の用語は、とばして知らせる
RELATIONS = [
    ("ProductionPlan", "usedToCalculate", "DeliveryEstimate"),
    ("PartsCatalog", "usedToCalculate", "DeliveryEstimate"),
    ("PartsStock", "usedToCalculate", "DeliveryEstimate"),
    ("WarehouseStock", "usedToCalculate", "DeliveryEstimate"),
    ("ProcessProgress", "usedToCalculate", "ProductionResult"),
    ("ProductionPlan", "relatedTo", "WorkOrder"),
    ("ProductionResult", "relatedTo", "WorkOrder"),
    ("ProcessProgress", "relatedTo", "WorkOrder"),
    ("EquipmentStatus", "relatedTo", "ProcessProgress"),
    ("PartsStock", "relatedTo", "PartsCatalog"),
    ("orderId", "relatedTo", "WorkOrder"),
    ("lineItemId", "relatedTo", "WorkOrder"),
    ("failureReason", "relatedTo", "ProductionResult"),
    ("WarehouseStock", "relatedTo", "InventoryLevel"),
]


def terms():
    """用語名 → (表示名, 説明)"""
    out = {n: (f"{d} ({n})", text) for n, (d, _p, text) in CONCEPTS.items()}
    out.update({n: (f"{d} ({n})", text) for n, (d, text) in EXTRA_CONCEPTS.items()})
    out.update({n: (f"{d} ({n})", text) for n, (d, text, _c) in FIELDS.items()})
    return out


def relations():
    return [(f, "partOf", c) for f, (_d, _t, cs) in FIELDS.items() for c in cs] + RELATIONS


SERVICE_OF = {}  # データプロダクトごとに、トピックのあるサービスが違うときに指定する


def links():
    """(用語名, データプロダクト, 資産の種類) の一覧。データプロダクトが先"""
    by_concept = {n: p for n, (_d, p, _t) in CONCEPTS.items()}
    out = [(n, p, "dataProduct") for n, p in by_concept.items()]
    out += [(f, by_concept[c], "dataProduct") for f, (_d, _t, cs) in FIELDS.items() for c in cs if c in by_concept]
    return out + [(n, p, "topic") for n, p in by_concept.items()]


def register(call, apply):
    done = 0

    def step(label, exists, make):
        nonlocal done
        if exists:
            print(f"  ある      {label}")
            return exists
        done += 1
        print(f"  {'作成' if apply else '作成予定'}  {label}")
        return make() if apply else None

    def get(name):
        return call("GET", f"glossaryTerms/name/{quote(GLOSSARY + '.' + name)}", params={"fields": "relatedTerms"},
                    missing_ok=True)

    if not call("GET", f"glossaries/name/{quote(GLOSSARY)}", missing_ok=True):
        sys.exit(f"用語集 {GLOSSARY} がありません")
    found, planned = {}, set()
    for name, (display, text) in terms().items():
        term = get(name)
        term = step(f"用語 {name} — {display}", term,
                    lambda: call("POST", "glossaryTerms", {"glossary": GLOSSARY, "name": name, "displayName": display,
                                                           "description": text}))
        planned.add(name)
        if term:
            found[name] = term

    # 下書き (Draft) の用語の紐付けは、保留になって画面にも API にも出ない。このスクリプトが扱う用語を承認する
    # 用語の状態は承認ワークフローが管理していて、直接は変えられない (403)。一時停止して承認し、必ず再開する
    drafts = [(n, t) for n, t in found.items() if t.get("entityStatus", "Approved") != "Approved"]
    workflow = "governance/workflowDefinitions/name/GlossaryTermApprovalWorkflow"
    if drafts and apply:
        print("  承認ワークフローを一時停止します")
        call("PUT", f"{workflow}/suspend")
    try:
        for name, term in drafts:
            def approve(term=term, name=name):
                call("PATCH", f"glossaryTerms/{term['id']}", [{"op": "add", "path": "/entityStatus", "value": "Approved"}])
                after = get(name)
                if after.get("entityStatus") != "Approved":
                    sys.exit(f"用語を承認できませんでした: {name} (OpenMetadata の画面で承認してください)")
                return after
            step(f"承認 {name}", None, approve)
    finally:
        if drafts and apply:
            call("PUT", f"{workflow}/resume")
            print("  承認ワークフローを再開しました")

    for source, kind, target in relations():
        ends = {}
        for name in (source, target):
            ends[name] = found.get(name) or (None if name in planned else get(name))
        missing = [n for n in ends if not ends[n] and (apply or n not in planned)]
        if missing:
            print(f"  とばす    関係 {source} -{kind}-> {target} (用語がありません: {', '.join(missing)})")
            continue
        a, b = ends[source], ends[target]
        related = (get(source) or {}).get("relatedTerms") or [] if a else []
        exists = any((r.get("term") or r).get("fullyQualifiedName") == f"{GLOSSARY}.{target}" for r in related)
        step(f"関係 {source} -{kind}-> {target}", exists,
             lambda: call("POST", f"glossaryTerms/{a['id']}/relations",
                          {"term": {"id": b["id"], "type": "glossaryTerm"}, "relationType": kind}))

    # 概念の用語は、データプロダクトとトピックに付ける。項目の用語は、データプロダクトに付ける。
    # データプロダクトを先に付け、1 件の失敗では止めない
    services = [s["name"] for s in call("GET", "services/messagingServices", params={"limit": 100})["data"]]
    failed = []
    for name, product, kind in links():
        path = (f"dataProducts/name/{quote(product)}" if kind == "dataProduct"
                else f"topics/name/{quote(next(s for s in services if SERVICE_OF.get(product, products.SITE_SERVICE) in s) + '.dataproduct-' + product)}")
        asset = call("GET", path, params={"fields": "tags"}, missing_ok=True)
        if not asset:
            print(f"  とばす    紐付け {name} → {kind} {product} (ありません)")
            continue
        tagged = any(t.get("tagFQN") == f"{GLOSSARY}.{name}" for t in asset.get("tags") or [])
        def attach(asset=asset, kind=kind, name=name, product=product):
            # 資産のタグを、直接書き換える (用語の assets/add は非同期で、データプロダクトに効かないことがあったため)
            tag = {"tagFQN": f"{GLOSSARY}.{name}", "source": "Glossary", "labelType": "Manual", "state": "Confirmed"}
            path = "dataProducts" if kind == "dataProduct" else "topics"
            tags = asset.get("tags") or []
            op = [{"op": "add", "path": "/tags/-", "value": tag}] if tags else [{"op": "add", "path": "/tags", "value": [tag]}]
            call("PATCH", f"{path}/{asset['id']}", op)
            after = call("GET", f"{path}/{asset['id']}", params={"fields": "tags"})
            if not any(t.get("tagFQN") == tag["tagFQN"] for t in after.get("tags") or []):
                sys.exit(f"紐付けを書いたのに、タグに載っていません: {kind} {product} ← {name}")
            return after
        try:
            step(f"紐付け {name} → {kind} {product}", tagged, attach)
        except (Exception, SystemExit) as e:
            failed.append(f"{name} → {kind} {product}")
            print(f"  失敗      紐付け {name} → {kind} {product}: {e}")
    if failed:
        sys.exit(f"{len(failed)} 件の紐付けに失敗しました (上の「失敗」の行)。ほかは登録しました。作成した数: {done - len(failed)}")
    return done


def main():
    apply = "--apply" in sys.argv
    host, token = os.environ.get("OM_HOST", ""), os.environ.get("OM_TOKEN", "")
    if not host or not token:
        sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")
    call = products.Client(host, token)
    if apply and input(f"{host} に登録します。よければ yes: ").strip() != "yes":
        sys.exit("中止しました")
    n = register(call, apply)
    print(f"\n{'作成した数' if apply else '作成予定の数'}: {n}" + ("" if apply else " (--apply で登録します)"))


if __name__ == "__main__":
    main()
