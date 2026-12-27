#!/usr/bin/env python3
"""git のデータ契約 (datamesh-dataproducts/metadata/contracts) のうち、OpenMetadata に無い項目を戻す。

  export OM_HOST=https://...; read -s "OM_TOKEN?token: "; export OM_TOKEN
  python3 script/openmetadata-import-contracts.py ../datamesh-dataproducts/metadata            # 計画の表示 (何も変えない)
  python3 script/openmetadata-import-contracts.py ../datamesh-dataproducts/metadata --apply    # 反映 (yes の入力を求める)

戻すのは、説明・表示名・意味ルール・セキュリティ・SLA・利用条件。OpenMetadata で空の項目だけを書く
(--force を付けると、git と違う項目も git の内容にする)。契約やデータプロダクトは作らない。所有者は扱わない。
1 件の失敗では止めず、最後にまとめて知らせる。
"""
import importlib.util
import json
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIELDS = ["displayName", "description", "semantics", "security", "sla", "termsOfUse"]


def client(host, token):
    spec = importlib.util.spec_from_file_location("products", HERE / "openmetadata-register-factory-products.py")
    products = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(products)
    return products.Client(host, token), products.quote


def wanted(field, value):
    if field == "termsOfUse" and isinstance(value, dict):
        return {k: v for k, v in value.items() if k != "inherited"}
    return value


def plan(git, live, force=False):
    """PATCH の操作の一覧"""
    ops = []
    for field in FIELDS:
        value = wanted(field, git.get(field))
        if not value:
            continue
        now = wanted(field, live.get(field))
        if not now:
            ops.append({"op": "add", "path": f"/{field}", "value": value})
        elif force and now != value:
            ops.append({"op": "replace", "path": f"/{field}", "value": value})
    return ops


def restore(call, quote, folder, apply, force=False):
    done, failed = 0, []
    for path in sorted(Path(folder, "contracts").glob("*.json")):
        name = path.stem
        try:
            product = call("GET", f"dataProducts/name/{quote(name)}", missing_ok=True)
            live = product and call("GET", "dataContracts/entity",
                                    params={"entityId": product["id"], "entityType": "dataProduct"}, missing_ok=True)
            if not live:
                print(f"  とばす    {name} (OpenMetadata に{'契約' if product else 'データプロダクト'}がありません)")
                continue
            ops = plan(json.loads(path.read_text(encoding="utf-8")), live, force)
            if not ops:
                print(f"  そのまま  {name}")
                continue
            print(f"  {'反映' if apply else '反映予定'}  {name}: {', '.join(o['path'][1:] for o in ops)}")
            if apply:
                call("PATCH", f"dataContracts/{live['id']}", ops)
            done += 1
        except (Exception, SystemExit) as e:
            failed.append(name)
            print(f"  失敗      {name}: {e}")
    if failed:
        sys.exit(f"{len(failed)} 件に失敗しました: {', '.join(failed)}")
    return done


def main(argv):
    flags = {a for a in argv if a.startswith("--")}
    args = [a for a in argv if not a.startswith("--")]
    host, token = os.environ.get("OM_HOST", "").rstrip("/"), os.environ.get("OM_TOKEN", "")
    if len(args) != 1 or not host or not token or not Path(args[0], "contracts").is_dir():
        sys.exit("使い方: OM_HOST と OM_TOKEN を設定して、python3 openmetadata-import-contracts.py <metadata フォルダー> [--apply] [--force]")
    apply = "--apply" in flags
    if apply and input(f"{host} の契約に書き込みます。よければ yes: ").strip() != "yes":
        sys.exit("中止しました")
    call, quote = client(host, token)
    n = restore(call, quote, args[0], apply, "--force" in flags)
    print(f"\n{'反映した数' if apply else '反映予定の数'}: {n}" + ("" if apply else " (--apply で反映します)"))


if __name__ == "__main__":
    main(sys.argv[1:])
