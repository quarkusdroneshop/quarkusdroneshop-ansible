#!/usr/bin/env python3
"""OpenMetadata に data quality のテストケースを追加する。

  既定は dry-run (何も作らない。作成するテストの一覧を表示するだけ)。
  実際に作るには --apply を付ける。

  export OM_HOST='https://openmetadata-openmetadata.apps.ocp.<domain>'
  export OM_TOKEN='<JWT>'          # OpenMetadata の Bot または管理者ユーザーの JWT
  ./script/openmetadata-add-tests.py                 # dry-run
  ./script/openmetadata-add-tests.py --apply         # 作成

テーブルの FQN は OpenMetadata に取り込まれている名前で決まる。存在しない FQN は
作成前に GET で確認し、見つからないものはスキップして最後に一覧表示する。
作成は PUT (create-or-update) なので、同名のテストがあれば上書きされるだけで重複しない。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

CSITE = "dataproducts-trino-csite.iceberg.dataproducts"
ASITE_PG = "external-shop-cluster-postgres-asite:5432.droneshopdb.droneshop"


def row_count(name, fqn, minimum, desc):
    return dict(name=name, table=fqn, column=None, definition="tableRowCountToBeBetween",
                params=[{"name": "minValue", "value": str(minimum)}], description=desc)


def col(name, fqn, column, definition, params, desc):
    return dict(name=name, table=fqn, column=column, definition=definition,
                params=params, description=desc)


def sql(name, fqn, query, desc):
    return dict(name=name, table=fqn, column=None, definition="tableCustomSQLQuery",
                params=[{"name": "sqlExpression", "value": query},
                        {"name": "strategy", "value": "COUNT"},
                        {"name": "threshold", "value": "0"}],
                description=desc)


TESTS = []
for line in ("qdca10", "qdca10pro"):
    t = f"{CSITE}.{line}_lead_time"
    TESTS += [
        row_count(f"csite-{line}-has-data", t, 1,
                  f"{line} のリードタイムが 1 行以上あること (Flink ジョブが Iceberg へ書けている)"),
        col(f"csite-{line}-lead-time-positive", t, "lead_time_seconds", "columnValuesToBeBetween",
            [{"name": "minValue", "value": "0"}], "リードタイム(秒)が 0 以上であること"),
        col(f"csite-{line}-item-id-not-null", t, "item_id", "columnValuesToBeNotNull", [],
            "item_id が NULL でないこと"),
        sql(f"csite-{line}-fulfilled-after-placed", t,
            f"SELECT COUNT(*) FROM iceberg.dataproducts.{line}_lead_time WHERE fulfilled_at < placed_at",
            "完了時刻が受付時刻より前の行が 0 件であること"),
    ]
for tbl in ("sales_trends_5m", "sales_trends_daily"):
    TESTS.append(row_count(
        f"csite-{tbl.replace('_', '-')}-has-data", f"{CSITE}.{tbl}", 1,
        f"{tbl} が 1 行以上あること (売上トレンドの Flink ジョブが Iceberg へ書けている)"))
# B サイト: Flink ジョブが Iceberg へ書く設計のテーブル (customer-360 / inventory-analytics)。
# 空のままなら、ジョブが動いていない/コミットされていない不具合として失敗させる。
BSITE = "dataproducts-trino-bsite.iceberg.dataproducts"
for tbl, job in (("customer_events_history", "customer-360"),
                 ("inventory_turnover", "inventory-analytics"),
                 ("stockout_risk", "inventory-analytics"),
                 ("component_stock_events", "inventory-event"),
                 ("component_stock_current", "inventory-event")):
    TESTS.append(row_count(
        f"bsite-{tbl.replace('_', '-')}-has-data", f"{BSITE}.{tbl}", 1,
        f"{tbl} が 1 行以上あること ({job} の Flink ジョブが Iceberg へ書けている)"))
# A サイト: order-events の Flink ジョブが Iceberg へ書く設計のテーブル (履歴 + 最新状態)。
# サービス名は B/C と同じ命名 (dataproducts-trino-<site>) を想定。取り込み後に FQN を要確認。
ASITE = "dataproducts-trino-asite.iceberg.dataproducts"
for tbl in ("order_events_history", "order_events_current"):
    TESTS.append(row_count(
        f"asite-{tbl.replace('_', '-')}-has-data", f"{ASITE}.{tbl}", 1,
        f"{tbl} が 1 行以上あること (order-events の Flink ジョブが Iceberg へ書けている)"))
TESTS += [
    # 実 DB の lineitems は id(uuid)/order_id/item/... で、itemid 列は無い。
    # OpenMetadata のメタデータが古いと id が見つからず 400 になるため、
    # A の Postgres メタデータを再取り込みしてから作成する。
    col("lineitems-id-unique", f"{ASITE_PG}.lineitems", "id", "columnValuesToBeUnique", [],
        "lineitems.id が一意であること"),
]


class OM:
    def __init__(self, host, token):
        self.host, self.token = host.rstrip("/"), token

    def call(self, method, path, body=None):
        req = urllib.request.Request(
            self.host + path, method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, {"error": e.read().decode(errors="replace")[:300]}


def entity_link(t):
    base = f"<#E::table::{t['table']}"
    return base + (f"::columns::{t['column']}>" if t["column"] else ">")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true", help="実際に作成する (既定は dry-run)")
    args = ap.parse_args()

    print(f"{'APPLY' if args.apply else 'DRY-RUN'}: {len(TESTS)} 件")
    for t in TESTS:
        print(f"  {t['name']:42s} {t['definition']:26s} {t['table'].split('.')[-1]}"
              + (f".{t['column']}" if t["column"] else ""))
    if not args.apply:
        print("\n(dry-run のため何も作成していません。作成するには --apply)")
        return 0

    host, token = os.environ.get("OM_HOST"), os.environ.get("OM_TOKEN")
    if not host or not token:
        print("OM_HOST と OM_TOKEN を環境変数に設定してください", file=sys.stderr)
        return 2
    om = OM(host, token)

    created, skipped = [], []
    for t in TESTS:
        status, _ = om.call("GET", "/api/v1/tables/name/" + urllib.parse.quote(t["table"], safe=""))
        if status != 200:
            skipped.append((t["name"], f"テーブルが見つからない (HTTP {status}): {t['table']}"))
            continue
        body = {"name": t["name"], "description": t["description"],
                "entityLink": entity_link(t), "testDefinition": t["definition"],
                "parameterValues": t["params"]}
        status, res = om.call("PUT", "/api/v1/dataQuality/testCases", body)
        (created if status in (200, 201) else skipped).append(
            (t["name"], "OK" if status in (200, 201) else f"HTTP {status}: {res.get('error')}"))

    print(f"\n作成/更新: {sum(1 for _, m in created if m == 'OK')} 件")
    for n, m in skipped:
        print(f"  SKIP {n}: {m}")
    return 1 if skipped else 0


if __name__ == "__main__":
    sys.exit(main())
