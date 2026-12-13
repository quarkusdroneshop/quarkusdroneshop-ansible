#!/usr/bin/env python3
"""OpenMetadata: データベースサービスのメタデータ取り込みパイプラインを探して実行する。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-run-ingestion.py                       # ドライラン (一覧のみ)
  python3 script/openmetadata-run-ingestion.py --apply               # 実行して完了まで待つ
  python3 script/openmetadata-run-ingestion.py --services a,b --apply
  python3 script/openmetadata-run-ingestion.py --fqn '全テストケース.<id>' --apply   # 名前で 1 本だけ実行

既定は読み取りのみ。--apply を付けた時だけ、見つかった metadata パイプラインを実行する。
パイプラインが無いサービスは、作成せずに報告するだけ (作成は画面から: サービス → Agents → Add)。
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")

DEFAULT_SERVICES = "dataproducts-trino-asite,dataproducts-trino-bsite"


def call(method, path, **params):
    url = f"{HOST}/api/v1/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(
        url, method=method, data=b"{}" if method == "POST" else None,
        headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:300]}


def last_run(pipeline_fqn):
    """直近の実行 (state, startDate) を返す。無ければ (None, None)。"""
    code, body = call("GET", f"services/ingestionPipelines/{urllib.parse.quote(pipeline_fqn, safe='')}"
                      "/pipelineStatus", limit=1)
    runs = body.get("data") or []
    if code != 200 or not runs:
        return None, None
    return runs[0].get("pipelineState"), runs[0].get("startDate")


ap = argparse.ArgumentParser()
ap.add_argument("--services", default=DEFAULT_SERVICES, help="サービス名 (カンマ区切り)")
ap.add_argument("--fqn", help="パイプラインの fullyQualifiedName を指定して、そのパイプラインだけを対象にする")
ap.add_argument("--apply", action="store_true", help="実際に実行する (既定はドライラン)")
ap.add_argument("--timeout", type=int, default=600, help="完了待ちの上限 (秒)")
args = ap.parse_args()

targets = []  # (service, pipeline dict)
services = [] if args.fqn else [s.strip() for s in args.services.split(",") if s.strip()]
if args.fqn:
    code, p = call("GET", f"services/ingestionPipelines/name/{urllib.parse.quote(args.fqn, safe='')}")
    if code != 200:
        sys.exit(f"パイプライン取得失敗 HTTP {code}: {p.get('error', '')}")
    state, started = last_run(p["fullyQualifiedName"])
    print(f"[{p.get('pipelineType')}] {p['name']}  enabled={p.get('enabled')}  直近={state or '実行履歴なし'}")
    targets.append((p.get("pipelineType"), p, started))
for svc in services:
    code, body = call("GET", "services/ingestionPipelines", service=svc,
                      serviceType="databaseService", pipelineType="metadata", limit=50)
    if code != 200:
        print(f"[{svc}] 取得失敗 HTTP {code}: {body.get('error', '')}")
        continue
    pipes = body.get("data") or []
    if not pipes:
        print(f"[{svc}] metadata パイプラインがありません (サービス名の誤り、または未作成)")
        continue
    for p in pipes:
        state, started = last_run(p["fullyQualifiedName"])
        print(f"[{svc}] {p['name']}  enabled={p.get('enabled')}  直近={state or '実行履歴なし'}")
        targets.append((svc, p, started))

if not targets:
    sys.exit("実行できるパイプラインがありません")
if not args.apply:
    print("\nドライランです。実行するには --apply を付けてください。")
    sys.exit(0)

print()
launched = []
for svc, p, before in targets:
    code, body = call("POST", f"services/ingestionPipelines/trigger/{p['id']}")
    print(f"[{svc}] {p['name']} を実行: HTTP {code}" + ("" if code < 300 else f" {body.get('error', '')}"))
    if code < 300:
        launched.append((svc, p, before))

deadline = time.time() + args.timeout
pending = list(launched)
while pending and time.time() < deadline:
    time.sleep(10)
    still = []
    for svc, p, before in pending:
        state, started = last_run(p["fullyQualifiedName"])
        fresh = started is not None and started != before
        if fresh and state in ("success", "failed", "partialSuccess"):
            print(f"[{svc}] {p['name']}: {state}")
        else:
            still.append((svc, p, before))
    pending = still
for svc, p, _ in pending:
    print(f"[{svc}] {p['name']}: 待ち時間切れ (画面で状態を確認してください)")
sys.exit(0 if not pending else 1)
