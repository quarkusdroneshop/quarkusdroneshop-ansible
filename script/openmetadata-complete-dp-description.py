#!/usr/bin/env python3
"""OpenMetadata: データプロダクトの説明文に、足りない節 (契約内容・データ資産・利用条件) を足す。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-complete-dp-description.py assembly-order-work           # 確認だけ (書き込まない)
  python3 script/openmetadata-complete-dp-description.py assembly-order-work --apply   # 適用

お手本 (assembly-line-qdca10pro) と同じ並びにする: 冒頭の説明 → 契約内容 → データ資産 → 入出力ポート → 利用条件。
- 既にある節 (入出力ポートなど) と冒頭の説明は、そのまま残す。無い節だけを足す。
- 契約内容は、その製品の OpenMetadata のデータ契約 (SLA・保持期間・データ分類) から作る。契約に無い項目 (SLA ティア等) は書かない。
- データ資産・利用条件は、datamesh-console/products.json (配線情報) から作る。
"""
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ORDER = ["契約内容", "データ資産", "入出力ポート", "利用条件"]
UNIT_JA = {"second": "秒", "minute": "分", "hour": "時間", "day": "日", "week": "週間", "month": "か月", "year": "年"}


def dur(d):
    """{"value":1,"unit":"minute"} → '1分'。"""
    if not d:
        return ""
    n = d.get("value", d.get("interval", d.get("period")))
    return f"{n}{UNIT_JA.get(d.get('unit', ''), d.get('unit', ''))}" if n is not None else ""


def split_sections(text):
    """説明文を (冒頭, {見出し: 本文}) に分ける。見出しは '## ' で始まる行。"""
    parts = re.split(r"(?m)^##\s+(.+?)\s*$", text or "")
    head = parts[0].strip()
    return head, {parts[i].strip(): parts[i + 1].strip() for i in range(1, len(parts) - 1, 2)}


def contract_lines(c):
    sla, sec = (c or {}).get("sla") or {}, (c or {}).get("security") or {}
    lines = []
    if sla.get("availabilityTime"):
        lines.append(f"- 可用性: {sla['availabilityTime']}")
    if sla.get("maxLatency"):
        lines.append(f"- データ鮮度: {dur(sla['maxLatency'])}以内")
    if sla.get("refreshFrequency"):
        lines.append(f"- 更新頻度: {dur(sla['refreshFrequency'])}ごと")
    if sla.get("retention"):
        lines.append(f"- 保持期間: {dur(sla['retention'])}")
    if sec.get("dataClassification"):
        lines.append(f"- データ分類: {sec['dataClassification']}")
    if sla.get("timezone"):
        lines.append(f"- タイムゾーン: {sla['timezone']}")
    return "\n".join(lines)


def asset_lines(p):
    lines = []
    if p.get("outputs"):
        lines.append("- Kafkaトピック (出力): " + ", ".join(p["outputs"]))
    if p.get("subjects"):
        lines.append("- スキーマ (Apicurio subject): " + ", ".join(p["subjects"]))
    if p.get("flink_job"):
        lines.append(f"- Flinkジョブ: {p['flink_job']}")
    if p.get("iceberg"):
        lines.append("- Iceberg テーブル: " + ", ".join(p["iceberg"]))
    if p.get("trino"):
        lines.append("- Trino ビュー: " + ", ".join(p["trino"]))
    return "\n".join(lines)


def usage_lines(p):
    items = [s.strip() for s in re.split(r"。", p.get("usage") or "") if s.strip()]
    return "\n".join(f"- {s}" for s in items)


def build_description(current, contract, product):
    """足りない節だけを足した説明文を返す (既存の節と冒頭は、そのまま)。"""
    head, secs = split_sections(current)
    made = {"契約内容": contract_lines(contract), "データ資産": asset_lines(product), "利用条件": usage_lines(product)}
    for name, body in made.items():
        if name not in secs and body:
            secs[name] = body
    out = [head] if head else []
    for name in ORDER + [k for k in secs if k not in ORDER]:
        if name in secs:
            out.append(f"## {name}\n{secs[name]}")
    return "\n\n".join(out) + "\n"


def main():
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if not host or not token:
        sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        sys.exit("使い方: python3 script/openmetadata-complete-dp-description.py <データプロダクト名> [--apply]")
    name, apply = args[0], "--apply" in sys.argv

    def call(method, path, body=None, params=None, ctype="application/json"):
        url = f"{host}/api/v1/{path}" + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, method=method,
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            sys.exit(f"HTTP {e.code}: {method} {url}\n{e.read().decode(errors='replace')[:600]}")

    dp = call("GET", f"dataProducts/name/{urllib.parse.quote(name)}", params={"fields": "domains"})
    try:
        contract = call("GET", "dataContracts/entity", params={"entityId": dp["id"], "entityType": "dataProduct"})
    except SystemExit:
        contract = None
    here = os.path.dirname(os.path.abspath(__file__))
    prod_file = os.path.join(here, "..", "..", "datamesh-console", "products.json")
    data = json.load(open(prod_file, encoding="utf-8"))
    product = next((x for x in (data if isinstance(data, list) else data.get("products", [])) if x["id"] == name), {})
    if not product:
        print(f"注意: {prod_file} に {name} が無いので、データ資産・利用条件は足しません")

    new = build_description(dp.get("description") or "", contract, product)
    old = (dp.get("description") or "").strip() + "\n"
    if new == old:
        print("足りない節は、ありません。変更しません。")
        return
    print(f"== {name}: 変更後の説明文 ==\n{new}")
    if not apply:
        print("(確認だけです。書き込むには --apply を付けてください)")
        return
    call("PATCH", f"dataProducts/{dp['id']}", [{"op": "replace", "path": "/description", "value": new}],
         ctype="application/json-patch+json")
    print("説明文を更新しました")


if __name__ == "__main__":
    main()
