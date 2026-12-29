#!/usr/bin/env python3
"""Iceberg のテーブル定義 (datamesh-dataproducts の iceberg/*.sql。Trino の書き方) を、
Iceberg REST Catalog の「テーブル作成」の要求にする。1 行に 1 テーブルの JSON を出す。知らない書き方は、失敗にする"""
import json
import re
import sys

TYPES = {"VARCHAR": "string", "TIMESTAMP(3)": "timestamp", "TIMESTAMP(6)": "timestamp", "BIGINT": "long",
         "INTEGER": "int", "INT": "int", "DOUBLE": "double", "BOOLEAN": "boolean", "DATE": "date"}

# upsert するテーブルのキー列 (Flink の SQL の PRIMARY KEY と同じ)。Trino の書き方では指定できないので、ここで持つ。
# 指定が無いと、upsert するジョブが "Equality field columns shouldn't be empty" で失敗する
KEYS = {"order_events_current": ["order_id", "location"], "component_stock_current": ["sku_id"]}


def split_top(text):
    out, depth, cur = [], 0, ""
    for c in text:
        depth += (c == "(") - (c == ")")
        if c == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += c
    return [x.strip() for x in out + [cur] if x.strip()]


def column_type(t):
    t = " ".join(t.split()).upper()
    m = re.fullmatch(r"DECIMAL\s*\(\s*(\d+)\s*,\s*(\d+)\s*\)", t)
    if m:
        return f"decimal({m[1]},{m[2]})"
    if t not in TYPES:
        raise ValueError(f"知らない型です: {t}")
    return TYPES[t]


def nested_type(t, last_id):
    """ARRAY(x) は list。要素にも、ほかと重ならない ID が要る"""
    m = re.fullmatch(r"\s*ARRAY\s*\((.*)\)\s*", t, re.S | re.I)
    if not m:
        return column_type(t), last_id
    element, last_id = nested_type(m[1], last_id + 1)
    return {"type": "list", "element-id": last_id, "element": element, "element-required": False}, last_id


def tables(sql):
    sql = re.sub(r"--[^\n]*", "", sql)
    statements = [s.strip() for s in sql.split(";")]
    # あとから足した列 (ALTER TABLE ... ADD COLUMN) は、定義の末尾に加える
    added = {}
    for stmt in statements:
        if not stmt.upper().startswith("ALTER TABLE"):
            continue
        m = re.fullmatch(r"ALTER TABLE\s+iceberg\.dataproducts\.(\w+)\s+ADD COLUMN IF NOT EXISTS\s+(\w+\s+.+)", stmt, re.S)
        if not m:
            raise ValueError(f"知らない書き方です: {stmt[:60]}")
        added.setdefault(m[1], []).append(m[2])
    for stmt in statements:
        if not stmt.upper().startswith("CREATE TABLE"):
            continue
        m = re.fullmatch(r"CREATE TABLE IF NOT EXISTS\s+iceberg\.dataproducts\.(\w+)\s*\((.*)\)\s*WITH\s*\((.*)\)", stmt, re.S)
        if not m:
            raise ValueError(f"知らない書き方です: {stmt[:60]}")
        name, body, props = m.groups()
        fields, ids = [], {}
        columns = split_top(body)
        names = {c.split(None, 1)[0] for c in columns}
        columns += [c for c in added.get(name, []) if c.split(None, 1)[0] not in names]
        last_id = len(columns)
        for i, col in enumerate(columns, 1):
            cname, ctype = col.split(None, 1)
            ids[cname] = i
            ftype, last_id = nested_type(ctype, last_id)
            fields.append({"id": i, "name": cname, "required": cname in KEYS.get(name, []), "type": ftype})
        spec = []
        part = re.search(r"partitioning\s*=\s*ARRAY\s*\[(.*?)\]", props, re.S)
        for n, item in enumerate(re.findall(r"'([^']+)'", part[1]) if part else []):
            t = re.fullmatch(r"(year|month|day|hour)\((\w+)\)", item)
            transform, col = (t[1], t[2]) if t else ("identity", item)
            spec.append({"source-id": ids[col], "field-id": 1000 + n,
                         "name": col if transform == "identity" else f"{col}_{transform}", "transform": transform})
        schema = {"type": "struct", "schema-id": 0, "fields": fields}
        if name in KEYS:
            schema["identifier-field-ids"] = [ids[c] for c in KEYS[name]]
        yield {"name": name, "schema": schema,
               "partition-spec": {"spec-id": 0, "fields": spec}, "properties": {"write.format.default": "parquet"}}


def missing_columns(want, loaded):
    """定義 (want) にあって、いまのテーブル (LoadTable の応答) に無い列"""
    meta = loaded["metadata"]
    current = next(s for s in meta["schemas"] if s["schema-id"] == meta["current-schema-id"])
    have = {f["name"] for f in current["fields"]}
    return current, [f for f in want["schema"]["fields"] if f["name"] not in have]


def add_columns_commit(want, loaded):
    """足りない列を足す、テーブル更新の要求。足りなければ None。既存の列は、変えない"""
    meta = loaded["metadata"]
    current, missing = missing_columns(want, loaded)
    if not missing:
        return None
    last = meta["last-column-id"]
    new = []
    for field in missing:
        last += 1
        ftype, field_id = field["type"], last
        if isinstance(ftype, dict):     # list の要素にも、新しい ID を振る
            last += 1
            ftype = {**ftype, "element-id": last}
        new.append({"id": field_id, "name": field["name"], "required": False, "type": ftype})
    schema = {**current, "schema-id": max(s["schema-id"] for s in meta["schemas"]) + 1, "fields": current["fields"] + new}
    return {"requirements": [{"type": "assert-table-uuid", "uuid": meta["table-uuid"]},
                             {"type": "assert-current-schema-id", "current-schema-id": meta["current-schema-id"]}],
            "updates": [{"action": "add-schema", "schema": schema, "last-column-id": last},
                        {"action": "set-current-schema", "schema-id": -1}]}


if __name__ == "__main__":
    if sys.argv[1] in ("--missing", "--commit"):   # 定義は引数、LoadTable の応答は標準入力
        want, loaded = json.loads(sys.argv[2]), json.load(sys.stdin)
        if sys.argv[1] == "--missing":
            print("\n".join(f["name"] for f in missing_columns(want, loaded)[1]))
        else:
            commit = add_columns_commit(want, loaded)
            print(json.dumps(commit, ensure_ascii=False) if commit else "")
        sys.exit(0)
    for path in sys.argv[1:]:
        with open(path, encoding="utf-8") as f:
            for table in tables(f.read()):
                print(json.dumps(table, ensure_ascii=False))
