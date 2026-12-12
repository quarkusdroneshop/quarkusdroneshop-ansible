#!/usr/bin/env python3
"""OpenMetadata: プロファイラ用パイプラインの computeTableMetrics を true にして再デプロイ・再実行する。

背景: droneshopdb-sample-data は computeTableMetrics / computeColumnMetrics がともに false のため
"No profile data computed" で必ず失敗する (サンプルデータ取得だけが目的の設定)。
テーブルメトリクスを有効にすると計算対象ができ、失敗しなくなる見込み (要実行確認)。

  export OM_HOST=https://openmetadata-openmetadata.apps.ocp.7pfxz.sandbox213.opentlc.com
  read -s OM_TOKEN; export OM_TOKEN      # JWT。チャットに貼らないこと
  python3 script/openmetadata-enable-table-metrics.py            # 現状表示のみ (変更しない)
  python3 script/openmetadata-enable-table-metrics.py --apply    # 変更 → 再デプロイ → 再実行 (確認あり)

変更するのは sourceConfig.config.computeTableMetrics の 1 項目のみ。
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

HOST = os.environ.get("OM_HOST", "").rstrip("/")
TOKEN = os.environ.get("OM_TOKEN", "")
DEFAULT_FQN = "external-shop-cluster-postgres-asite:5432.droneshopdb-sample-data"
if not HOST or not TOKEN:
    sys.exit("OM_HOST と OM_TOKEN を環境変数に設定してください")


def call(method, path, body=None, content_type="application/json"):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(f"{HOST}/api/v1/{path}", data=data, method=method,
                                 headers={"Authorization": f"Bearer {TOKEN}",
                                          "Content-Type": content_type})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")[:500]


ap = argparse.ArgumentParser()
ap.add_argument("--fqn", default=DEFAULT_FQN, help="対象パイプラインの完全修飾名")
ap.add_argument("--apply", action="store_true", help="実際に変更・再デプロイ・再実行する")
args = ap.parse_args()

status, p = call("GET", f"services/ingestionPipelines/name/{urllib.parse.quote(args.fqn, safe='')}")
if status != 200:
    sys.exit(f"取得に失敗: HTTP {status}: {p}")
cfg = p["sourceConfig"]["config"]
if cfg.get("type") != "Profiler":
    sys.exit(f"Profiler 用ではありません (type={cfg.get('type')})。中止します")

print(f"対象       : {p['fullyQualifiedName']}  (id={p['id']})")
print(f"現在の設定 : computeTableMetrics={cfg.get('computeTableMetrics')}  "
      f"computeColumnMetrics={cfg.get('computeColumnMetrics')}")
print(f"テーブル   : {cfg.get('tableFilterPattern', {}).get('includes')}")
if cfg.get("computeTableMetrics") is True:
    sys.exit("すでに computeTableMetrics=true です。変更不要です")
print("\n実行する操作:")
print("  1. PATCH  computeTableMetrics: false -> true")
print("  2. POST   deploy  (パイプライン定義の再デプロイ)")
print("  3. POST   trigger (再実行)")
if not args.apply:
    sys.exit("\n--apply が無いので、何も変更しませんでした")
if input("\n上記を実行します。よろしいですか? [yes/N]: ").strip() != "yes":
    sys.exit("中止しました")

patch = [{"op": "add", "path": "/sourceConfig/config/computeTableMetrics", "value": True}]
for label, method, path, body, ctype in (
    ("PATCH ", "PATCH", f"services/ingestionPipelines/{p['id']}", patch, "application/json-patch+json"),
    ("deploy", "POST", f"services/ingestionPipelines/deploy/{p['id']}", {}, "application/json"),
    ("trigger", "POST", f"services/ingestionPipelines/trigger/{p['id']}", {}, "application/json"),
):
    st, res = call(method, path, body, ctype)
    print(f"  {label}: HTTP {st}")
    if st >= 300:
        sys.exit(f"失敗: {res}\n以降の操作は行いませんでした")
print("\n完了。数分後に openmetadata-failed-pipelines.py で状態を確認してください。")
