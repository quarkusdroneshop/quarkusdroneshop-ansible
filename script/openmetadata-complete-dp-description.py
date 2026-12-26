#!/usr/bin/env python3
"""OpenMetadata: データプロダクトの説明文に、足りない節 (契約内容・データ資産・利用条件) を足す。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-complete-dp-description.py assembly-order-work           # 確認だけ (書き込まない)
  python3 script/openmetadata-complete-dp-description.py assembly-order-work --apply   # 適用
  python3 script/openmetadata-complete-dp-description.py --factory --apply             # 工場デモの 8 つをまとめて
  python3 script/openmetadata-complete-dp-description.py --factory --offline           # 接続せず、できあがりだけ見る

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

ORDER = ["概要", "契約内容", "データ資産", "入出力ポート", "利用条件"]
# 工場デモで増えた 8 つ (説明が 1 行しかない)。--factory で、まとめて処理する
FACTORY = ["delivery-estimate", "production-plan", "production-result", "parts-catalog", "parts-stock",
           "process-progress", "equipment-status", "warehouse-stock"]
TYPE_JA = {"source-aligned": "ソースアライン型 (業務アプリが発行)", "consumer-aligned": "コンシューマーアライン型 (利用側の目的で加工)", "aggregate": "集約型 (複数を集計)"}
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
    if not sla.get("maxLatency"):      # OpenMetadata の項目に載らなかった ODCS の遅延 (保存してある元の文書から)
        try:
            doc = json.loads(((c or {}).get("odcsPreservedFields") or {}).get("document") or "{}")
            for sp in doc.get("slaProperties") or []:
                if sp.get("property") == "latency" and sp.get("value") is not None:
                    lines.append(f"- データ鮮度: {sp['value']}{ {'s': '秒', 'm': '分', 'h': '時間', 'd': '日'}.get(sp.get('unit'), sp.get('unit') or '') }以内")
        except ValueError:
            pass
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


def overview_lines(p):
    """冒頭の説明の下に置く「概要」。1 行の説明だけの製品に、種類・ドメイン・オーナー・目的・タグを足す。"""
    lines = []
    if p.get("type"):
        lines.append(f"- 種類: {TYPE_JA.get(p['type'], p['type'])}")
    if p.get("domain"):
        lines.append(f"- ドメイン: {p['domain']}")
    if p.get("team"):
        lines.append(f"- オーナーチーム: {p['team']}")
    if p.get("version"):
        lines.append(f"- バージョン: {p['version']} (状態: {p.get('status') or '-'})")
    if p.get("usage"):
        lines.append(f"- 目的: {p['usage'].rstrip('。')}")
    if p.get("tags"):
        lines.append("- タグ: " + ", ".join(p["tags"]))
    return "\n".join(lines)


def ports_lines(p):
    """入出力ポート。入力 (読むトピック) と出力 (公開するトピック) を、1 行ずつ書く。"""
    lines = []
    for t in p.get("inputs") or []:
        lines.append(f"- 入力: {t} (Kafka トピック)")
    if not p.get("inputs"):
        lines.append("- 入力: なし (業務アプリが直接発行する)")
    for t in p.get("outputs") or []:
        subj = [x for x in (p.get("subjects") or []) if x.startswith(t)]
        lines.append(f"- 出力: {t} (Kafka トピック)" + (f"。スキーマ: {', '.join(subj)} (Apicurio Registry)" if subj else ""))
    return "\n".join(lines)


def usage_lines(p):
    items = [s.strip() for s in re.split(r"。", p.get("usage") or "") if s.strip()]
    return "\n".join(f"- {s}" for s in items)


def terms_lines(c):
    """契約の利用規約 (番号付きの行) を、箇条書きにする。"""
    txt = ((c or {}).get("termsOfUse") or {}).get("content") or ""
    return "\n".join("- " + re.sub(r"^\d+\.\s*", "", ln.strip()) for ln in txt.splitlines() if re.match(r"^\s*\d+\.\s", ln))


def build_description(current, contract, product):
    """足りない節だけを足した説明文を返す (既存の節と冒頭は、そのまま)。"""
    head, secs = split_sections(current)
    made = {"概要": overview_lines(product), "契約内容": contract_lines(contract), "データ資産": asset_lines(product),
            "入出力ポート": ports_lines(product) if product else "", "利用条件": "\n".join(x for x in (usage_lines(product), terms_lines(contract)) if x)}
    for name, body in made.items():
        if name not in secs and body:
            secs[name] = body
    out = [head] if head else []
    for name in ORDER + [k for k in secs if k not in ORDER]:
        if name in secs:
            out.append(f"## {name}\n{secs[name]}")
    return "\n\n".join(out) + "\n"


def load_product(name):
    here = os.path.dirname(os.path.abspath(__file__))
    prod_file = os.path.join(here, "..", "..", "datamesh-console", "products.json")
    data = json.load(open(prod_file, encoding="utf-8"))
    product = next((x for x in (data if isinstance(data, list) else data.get("products", [])) if x["id"] == name), {})
    if not product:
        print(f"注意: {prod_file} に {name} が無いので、データ資産・利用条件などは足しません")
    return product


def main():
    flags = [a for a in sys.argv[1:] if a.startswith("--")]
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    names = FACTORY if "--factory" in flags else args
    if not names:
        sys.exit("使い方: python3 script/openmetadata-complete-dp-description.py <データプロダクト名>... | --factory  [--apply | --offline]\n"
                 "  --factory  工場デモで増えた 8 つを、まとめて処理する\n"
                 "  --offline  OpenMetadata に接続せず、手元の契約ファイルから、できあがりを表示する (確認用)")
    apply, offline = "--apply" in flags, "--offline" in flags
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if not offline and (not host or not token):
        sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください (接続せずに確認するだけなら --offline)")

    def call(method, path, body=None, params=None, ctype="application/json"):
        url = f"{host}/api/v1/{path}" + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, method=method,
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            sys.exit(f"HTTP {e.code}: {method} {url}\n{e.read().decode(errors='replace')[:600]}")

    if apply and len(names) > 1:
        print(f"{len(names)} 件の説明文を更新します: {', '.join(names)}")
        if input("続けるなら yes を入力: ").strip() != "yes":
            sys.exit("中止しました")
    for name in names:
        product = load_product(name)
        if offline:
            cf = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "datamesh-dataproducts", "metadata", "contracts", f"{name}.json")
            contract = json.load(open(cf, encoding="utf-8")) if os.path.exists(cf) else None
            current = (contract or {}).get("entity", {}).get("description", "") or product.get("description", "")
            dp = {"description": current}
        else:
            dp = call("GET", f"dataProducts/name/{urllib.parse.quote(name)}", params={"fields": "domains"})
            try:
                contract = call("GET", "dataContracts/entity", params={"entityId": dp["id"], "entityType": "dataProduct"})
            except SystemExit:
                contract = None
        new = build_description(dp.get("description") or "", contract, product)
        old = (dp.get("description") or "").strip() + "\n"
        if new == old:
            print(f"== {name}: 足りない節は、ありません。変更しません。")
            continue
        print(f"== {name}: 変更後の説明文 ==\n{new}")
        if offline or not apply:
            print("(確認だけです。書き込むには --apply を付けてください)\n")
            continue
        call("PATCH", f"dataProducts/{dp['id']}", [{"op": "replace", "path": "/description", "value": new}],
             ctype="application/json-patch+json")
        print(f"{name}: 説明文を更新しました\n")


if __name__ == "__main__":
    main()
