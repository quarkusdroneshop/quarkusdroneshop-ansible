#!/usr/bin/env python3
"""OpenMetadata: 直近の実行が失敗しているパイプラインと、そのログの末尾を表示する (読み取り専用)。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-failed-pipelines.py [--all] [--lines 40]

GET のみ。何も作成・変更・実行しない。--all で成功したものも一覧する。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")


def get(path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {TOKEN}"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return {"_error": f"HTTP {e.code}: {url}\n{e.read().decode(errors='replace')[:400]}"}


def ts(ms):
    return datetime.fromtimestamp(ms / 1000, timezone.utc).strftime("%Y-%m-%d %H:%M UTC") if ms else "-"


def trigger(pipeline_id):
    url = f"{HOST}/api/v1/services/ingestionPipelines/trigger/{pipeline_id}"
    req = urllib.request.Request(url, data=b"{}", method="POST",
                                 headers={"Authorization": f"Bearer {TOKEN}",
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return f"HTTP {r.status}"
    except urllib.error.HTTPError as e:
        return f"HTTP {e.code}: {e.read().decode(errors='replace')[:300]}"


ap = argparse.ArgumentParser()
ap.add_argument("--all", action="store_true")
ap.add_argument("--lines", type=int, default=40)
ap.add_argument("--trigger", action="store_true",
                help="失敗しているパイプラインを再実行する (確認あり。既定は TestSuite のみ)")
ap.add_argument("--types", default="TestSuite",
                help="--trigger の対象 pipelineType (カンマ区切り。例: TestSuite,metadata)")
ap.add_argument("--yes", action="store_true", help="--trigger の確認を省略する")
args = ap.parse_args()

pipelines, after = [], None
while True:
    q = {"limit": 100, "fields": "pipelineStatuses"}
    if after:
        q["after"] = after
    page = get("services/ingestionPipelines", **q)
    if "_error" in page:
        sys.exit(page["_error"])
    pipelines += page.get("data", [])
    after = (page.get("paging") or {}).get("after")
    if not after:
        break

print(f"パイプライン {len(pipelines)} 件\n")
shown = 0
for p in sorted(pipelines, key=lambda x: x.get("fullyQualifiedName", "")):
    st = p.get("pipelineStatuses") or {}
    if isinstance(st, list):  # 実行履歴のリストで返る版: 最新の実行を使う
        st = max(st, key=lambda s: s.get("startDate") or s.get("timestamp") or 0, default={})
    state = st.get("pipelineState", "(実行なし)")
    if state == "success" and not args.all:
        continue
    shown += 1
    print(f"== {p.get('fullyQualifiedName')}  [{p.get('pipelineType')}]  state={state}  "
          f"start={ts(st.get('startDate'))}  end={ts(st.get('endDate'))}")
    if state in ("failed", "partialSuccess"):
        logs = get(f"services/ingestionPipelines/logs/{p['id']}/last")
        if "_error" in logs:
            print("   (ログ取得失敗)", logs["_error"])
            continue
        for key, val in logs.items():
            if isinstance(val, str) and len(val) > 40:
                tail = val.strip().splitlines()[-args.lines:]
                print(f"   --- log[{key}] 末尾 {len(tail)} 行")
                print("\n".join("   " + line for line in tail))
if not shown:
    print("失敗しているパイプラインはありません")

if args.trigger:
    want = {t.strip() for t in args.types.split(",")}
    targets = []
    for p in pipelines:
        st = p.get("pipelineStatuses") or {}
        if isinstance(st, list):
            st = max(st, key=lambda s: s.get("startDate") or s.get("timestamp") or 0, default={})
        if st.get("pipelineState") == "failed" and p.get("pipelineType") in want:
            targets.append(p)
    print(f"\n--- 再実行の対象 ({args.types}): {len(targets)} 件")
    for p in targets:
        print("   ", p["fullyQualifiedName"])
    if not targets:
        sys.exit(0)
    if not args.yes and input("これらを再実行します。よろしいですか? [yes/N]: ").strip() != "yes":
        sys.exit("中止しました")
    results = []
    for p in targets:
        r = trigger(p["id"])
        results.append(r.startswith("HTTP 2"))
        print(f"   {p['fullyQualifiedName']}: {r}")
    ok = sum(results)
    print(f"\n依頼に成功 {ok} 件 / 失敗 {len(results) - ok} 件")
    if ok:
        print("数分後に、--trigger なしでもう一度実行して、状態を確認してください。")
