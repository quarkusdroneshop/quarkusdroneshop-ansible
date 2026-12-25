#!/usr/bin/env python3
"""工場デモで増えたデータプロダクト (8 つ) を、ソースから集めて OpenMetadata に登録する。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-register-factory-products.py            # 計画の表示 (何も変えない)
  python3 script/openmetadata-register-factory-products.py --apply    # 登録 (yes の入力を求める)

登録するもの: ドメイン、トピック (Avro スキーマ付き)、データプロダクト、トピックの紐付け、データ契約。
集め元: 各アプリの Avro、openshift/factory-demo/kafka-topics.yaml、openmetadata-new-product-contracts.py。
すでにあるものは上書きしない (画面で直した内容を残すため)。何度実行してもよい。
トークンには、ドメインとデータプロダクトを作れる権限 (admin など) が要る。
"""
import importlib.util
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("contracts", HERE / "openmetadata-new-product-contracts.py")
contracts = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(contracts)

TOPICS_YAML = HERE.parent / "openshift" / "factory-demo" / "kafka-topics.yaml"
NAMES = ["delivery-estimate", "production-plan", "production-result", "parts-catalog", "parts-stock",
         "process-progress", "equipment-status", "warehouse-stock"]
DOMAINS = {"生産管理": "納期見込み・生産計画・生産実績・部品に関するデータ",
           "製造": "工場の工程・設備・倉庫に関するデータ"}
# 工場のトピックは B サイトの Kafka に置く (OpenMetadata のメッセージングサービス名の一部で選ぶ)
SITE_SERVICE = os.environ.get("OM_SERVICE_MATCH", "kafka-bsite")


def title(name):
    return " ".join(w.capitalize() for w in name.split("-"))


def topic_settings(path=TOPICS_YAML):
    out = {}
    for doc in yaml.safe_load_all(path.read_text(encoding="utf-8")):
        if doc and doc.get("kind") == "KafkaTopic":
            out[doc["spec"].get("topicName") or doc["metadata"]["name"]] = doc["spec"]
    return out


def collect(workspace=contracts.WORKSPACE):
    """ソースから、登録する内容を組み立てる。"""
    settings = topic_settings()
    out = []
    for name in NAMES:
        app, domain, _keys, _sec, desc, _rules = contracts.PRODUCTS[name]
        topic = f"dataproduct-{name}"
        avsc = next((workspace / f"quarkusdroneshop-{app}" / "src" / "main").rglob(f"{topic}.avsc"))
        spec = settings[topic]
        out.append({"name": name, "title": title(name), "domain": domain, "app": app,
                    "description": f"{desc} ({app} が発行)。",
                    "topic": {"name": topic, "partitions": spec["partitions"], "replicationFactor": spec["replicas"],
                              "retentionTime": (spec.get("config") or {}).get("retention.ms"),
                              "description": desc,
                              "messageSchema": {"schemaType": "Avro", "schemaText": avsc.read_text(encoding="utf-8")}},
                    "contract": contracts.contract(name, workspace)})
    return out


class Client:
    def __init__(self, host, token):
        self.host, self.token = host.rstrip("/"), token

    def __call__(self, method, path, body=None, params=None, missing_ok=False):
        url = f"{self.host}/api/v1/{path}"
        if params:
            url += "?" + urllib.parse.urlencode(params)
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method,
                                     headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            if missing_ok and e.code == 404:
                return None
            sys.exit(f"{method} {path}: HTTP {e.code}: {e.read().decode(errors='replace')[:300]}")


def quote(s):
    return urllib.parse.quote(s, safe="")


def register(call, items, apply):
    services = [s["name"] for s in call("GET", "services/messagingServices", params={"limit": 100})["data"]]
    found = [s for s in services if SITE_SERVICE in s]
    if len(found) != 1:
        sys.exit(f"'{SITE_SERVICE}' を含むメッセージングサービスが 1 つに決まりません: {services}")
    service = found[0]
    done = 0

    def step(label, exists, make):
        nonlocal done
        if exists:
            print(f"  ある      {label}")
            return exists
        done += 1
        print(f"  {'作成' if apply else '作成予定'}  {label}")
        return make() if apply else None

    for domain in sorted({i["domain"] for i in items}):
        step(f"ドメイン {domain}", call("GET", f"domains/name/{quote(domain)}", missing_ok=True),
             lambda: call("PUT", "domains", {"name": domain, "domainType": "Source-aligned", "description": DOMAINS[domain]}))
    for i in items:
        t = i["topic"]
        fqn = f"{service}.{t['name']}"
        topic = step(f"トピック {fqn}", call("GET", f"topics/name/{quote(fqn)}", missing_ok=True),
                     lambda: call("PUT", "topics", dict({k: v for k, v in t.items() if v is not None}, service=service)))
        dp_path = f"dataProducts/name/{quote(i['name'])}"
        dp = step(f"データプロダクト {i['name']}", call("GET", dp_path, params={"fields": "domains"}, missing_ok=True),
                  lambda: call("PUT", "dataProducts", {"name": i["name"], "displayName": i["title"],
                                                       "description": i["description"], "domains": [i["domain"]]}))
        assets = []
        if dp and topic:
            assets = call("GET", f"dataProducts/name/{quote(i['name'])}/assets", params={"limit": 100}).get("data", [])
        linked = bool(topic) and any(a.get("id") == topic["id"] for a in assets)
        step(f"紐付け {i['name']} ← {t['name']}", linked,
             lambda: call("PUT", f"dataProducts/{quote(i['name'])}/assets/add", {"assets": [{"id": topic["id"], "type": "topic"}]}))
        contract = dp and call("GET", "dataContracts/entity", params={"entityId": dp["id"], "entityType": "dataProduct"},
                               missing_ok=True)
        step(f"データ契約 {i['name']}", contract and contract.get("id"),
             lambda: call("PUT", "dataContracts/odcs", i["contract"],
                          params={"entityId": dp["id"], "entityType": "dataProduct"}))
    return done


def main():
    apply = "--apply" in sys.argv
    host, token = os.environ.get("OM_HOST", ""), os.environ.get("OM_TOKEN", "")
    if not host or not token:
        sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")
    items = collect()
    call = Client(host, token)
    if apply and input(f"{host} に登録します。よければ yes: ").strip() != "yes":
        sys.exit("中止しました")
    n = register(call, items, apply)
    print(f"\n{'作成した数' if apply else '作成予定の数'}: {n}" + ("" if apply else " (--apply で登録します)"))


if __name__ == "__main__":
    main()
