#!/usr/bin/env python3
"""git にだけある 2 つのデータプロダクト (delivery-performance、order-tracking) を、OpenMetadata に登録する。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-register-git-products.py ../datamesh-dataproducts            # 計画の表示 (何も変えない)
  python3 script/openmetadata-register-git-products.py ../datamesh-dataproducts --apply    # 登録 (yes の入力を求める)

登録するもの: トピック (Avro スキーマ付き)、データプロダクト、トピックの紐付け、データ契約。
集め元: datamesh-dataproducts の schema/*.avsc と metadata/contracts、KafkaTopic の定義。
すでにあるものは上書きしない。ドメインは作らない (無ければ止まる)。用語は扱わない。
"""
import importlib.util
import json
import os
import sys
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
# 名前: (ドメイン, 発行するサイトのメッセージングサービス, KafkaTopic の定義 (ansible か dataproducts からの相対パス))
PRODUCTS = {
    "delivery-performance": ("ProductionControl", "kafka-bsite",
                             ("dataproducts", "dataproduct/dataproduct-delivery-performance/deploy/topics.yaml")),
    "order-tracking": ("Fulfillment", "kafka-asite", ("ansible", "openshift/factory-demo/kafka-topics.yaml")),
}


def factory():
    spec = importlib.util.spec_from_file_location("products", HERE / "openmetadata-register-factory-products.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def topic_spec(path, topic):
    for doc in yaml.safe_load_all(path.read_text(encoding="utf-8")):
        if doc and doc.get("kind") == "KafkaTopic" and topic in (doc["metadata"]["name"], doc["spec"].get("topicName")):
            return doc["spec"]
    sys.exit(f"{path} に KafkaTopic {topic} がありません")


def collect(repo, ansible=HERE.parent):
    """ソースから、登録する内容を組み立てる"""
    out = []
    for name, (domain, service, (where, rel)) in PRODUCTS.items():
        topic = f"dataproduct-{name}"
        avsc = next(Path(repo, "dataproduct", topic, "schema").glob("*.avsc")).read_text(encoding="utf-8")
        contract = json.loads(Path(repo, "metadata", "contracts", f"{name}.json").read_text(encoding="utf-8"))
        spec = topic_spec(Path(repo if where == "dataproducts" else ansible, rel), topic)
        out.append({"name": name, "title": " ".join(w.capitalize() for w in name.split("-")), "domain": domain,
                    "service": service, "description": contract["description"],
                    "topic": {"name": topic, "partitions": spec["partitions"], "replicationFactor": spec["replicas"],
                              "retentionTime": (spec.get("config") or {}).get("retention.ms"),
                              "messageSchema": {"schemaType": "Avro", "schemaText": avsc}},
                    "contract": contract})
    return out


def contract_body(contract, product_id):
    body = {k: contract[k] for k in ("name", "displayName", "description", "security", "sla") if contract.get(k)}
    terms = (contract.get("termsOfUse") or {}).get("content")
    if terms:
        body["termsOfUse"] = terms
    body["entity"] = {"id": product_id, "type": "dataProduct"}
    return body


def register(call, quote, items, apply):
    done = 0

    def step(label, exists, make):
        nonlocal done
        if exists:
            print(f"  ある      {label}")
            return exists
        done += 1
        print(f"  {'作成' if apply else '作成予定'}  {label}")
        return make() if apply else None

    services = [s["name"] for s in call("GET", "services/messagingServices", params={"limit": 100})["data"]]
    # 足りないものがあれば、何も作る前に止まる
    for i in items:
        found = [s for s in services if i["service"] in s]
        if len(found) != 1:
            sys.exit(f"'{i['service']}' を含むメッセージングサービスが 1 つに決まりません: {services}")
        i["service_name"] = found[0]
        if not call("GET", f"domains/name/{quote(i['domain'])}", missing_ok=True):
            sys.exit(f"ドメイン {i['domain']} がありません。openmetadata-register-factory-products.py を先に実行してください")

    for i in items:
        t = i["topic"]
        fqn = f"{i['service_name']}.{t['name']}"
        topic = step(f"トピック {fqn}",
                     call("GET", f"topics/name/{quote(fqn)}", params={"fields": "domains"}, missing_ok=True),
                     lambda: call("PUT", "topics", dict({k: v for k, v in t.items() if v is not None},
                                                        service=i["service_name"], domains=[i["domain"]])))
        current = [d.get("name") for d in (topic or {}).get("domains") or [] if not d.get("inherited")]
        if current and i["domain"] not in current:
            sys.exit(f"トピック {fqn} は別のドメイン {current} にあります。確認してください")
        if topic and not current:
            step(f"トピックのドメイン {t['name']} → {i['domain']}", False,
                 lambda: call("PUT", f"domains/{quote(i['domain'])}/assets/add",
                              {"assets": [{"id": topic["id"], "type": "topic"}]}))
        path = f"dataProducts/name/{quote(i['name'])}"
        product = step(f"データプロダクト {i['name']}", call("GET", path, missing_ok=True),
                       lambda: call("PUT", "dataProducts", {"name": i["name"], "displayName": i["title"],
                                                            "description": i["description"], "domains": [i["domain"]]}))
        linked = False
        if product and topic:
            assets = call("GET", f"{path}/assets", params={"limit": 100}).get("data", [])
            linked = any(a.get("id") == topic["id"] for a in assets)
        step(f"紐付け {i['name']} ← {t['name']}", linked,
             lambda: call("PUT", f"dataProducts/{quote(i['name'])}/assets/add",
                          {"assets": [{"id": topic["id"], "type": "topic"}]}))
        contract = product and call("GET", "dataContracts/entity",
                                    params={"entityId": product["id"], "entityType": "dataProduct"}, missing_ok=True)
        step(f"データ契約 {i['name']}", contract and contract.get("id"),
             lambda: call("POST", "dataContracts", contract_body(i["contract"], product["id"])))
    return done


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    apply = "--apply" in argv
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if len(args) != 1 or not host or not token:
        sys.exit("使い方: OM_HOST と OM_TOKEN を設定して、python3 openmetadata-register-git-products.py <datamesh-dataproducts> [--apply]")
    items = collect(args[0])
    if apply and input(f"{host} に登録します。よければ yes: ").strip() != "yes":
        sys.exit("中止しました")
    products = factory()
    n = register(products.Client(host, token), products.quote, items, apply)
    print(f"\n{'作成した数' if apply else '作成予定の数'}: {n}" + ("" if apply else " (--apply で登録します)"))


if __name__ == "__main__":
    main(sys.argv[1:])
