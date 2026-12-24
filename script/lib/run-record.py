#!/usr/bin/env python3
"""実行の記録 (runs/<id>.json) の作成・一覧・比較・削除。標準ライブラリだけ。値は秘密を含まない (変数は名前、秘密は名前だけ)。

使い方 (droneshop.sh が呼ぶ):
  run-record.py write  <state_dir> <id> <result> <rc> <command> <args...>   環境変数 RUN_* から記録を作る
  run-record.py list   <state_dir> [N]
  run-record.py show   <state_dir> <id>
  run-record.py compare <state_dir> [idA idB]      (既定: 直近の 2 件。古い方 → 新しい方)
  run-record.py delete <state_dir> <id>...         記録と、同じ id のログ (.stages / .verify / -*.log) を消す
  run-record.py prune  <state_dir> <N>             新しい N 件を残して消す
  run-record.py clear  <state_dir>                 すべて消す
"""
import json, os, re, subprocess, sys, time
from pathlib import Path

REPOS = ["quarkusdroneshop-ansible", "datamesh-dataproducts", "datamesh-console", "datamesh-ai-agent-platform",
         "tekton-pipelines", "developerhub-skeleton"]
SAFE_ID = re.compile(r"^[0-9]{8}-[0-9]{6}$")


def git_info(root: Path) -> dict:
    out = {}
    for name in REPOS:
        d = root if name == root.name else root.parent / name
        if not (d / ".git").exists():
            continue
        def g(*a):
            r = subprocess.run(["git", "-C", str(d), *a], capture_output=True, text=True)
            return r.stdout.strip() if r.returncode == 0 else ""
        out[name] = {"sha": g("rev-parse", "--short", "HEAD"), "branch": g("branch", "--show-current"),
                     "dirty": bool(g("status", "--porcelain"))}
    return out


def read_stages(logs: Path, rid: str) -> list:
    f = logs / f"{rid}.stages"
    rows = {}
    if f.exists():
        for line in f.read_text(encoding="utf-8", errors="replace").splitlines():
            p = line.split()
            if len(p) == 6 and p[0] == "@@STAGE":
                key = (p[2], p[3])
                if p[4] != "start":
                    rows[key] = {"stage": p[2], "site": p[3], "state": p[4], "seconds": int(p[5])}
                else:
                    rows.setdefault(key, {"stage": p[2], "site": p[3], "state": "start", "seconds": 0})
    return list(rows.values())


def read_verify(logs: Path, rid: str) -> list:
    """起動確認の記録 (.verify): @@VERIFY <時刻> <サイト> <deploy|route|login> <名前> <ok|ng|stopped> <詳細> [<ホスト>]"""
    f = logs / f"{rid}.verify"
    rows = []
    if f.exists():
        for line in f.read_text(encoding="utf-8", errors="replace").splitlines():
            p = line.split()
            if len(p) >= 7 and p[0] == "@@VERIFY":
                rows.append({"site": p[2], "kind": p[3], "name": p[4], "state": p[5], "detail": p[6],
                             **({"host": p[7]} if len(p) > 7 else {})})
    return rows


def cmd_write(sd, rid, result, rc, command, args):
    sd = Path(sd); root = Path(os.environ.get("RUN_ROOT", "."))
    logs = sd / "logs"; runs = sd / "runs"; runs.mkdir(parents=True, exist_ok=True)
    started = int(os.environ.get("RUN_STARTED", time.time())); now = int(time.time())
    stages = read_stages(logs, rid)
    rec = {"id": rid, "started": started, "finished": now, "seconds": now - started, "command": command, "args": args,
           "sites": os.environ.get("RUN_SITES", "").split(), "result": result, "rc": int(rc), "stages": stages,
           "git": git_info(root), "tag": os.environ.get("RUN_TAG", ""), "verify": read_verify(logs, rid),
           # 変数: 値は、画面の入力 (秘密ではないもの) だけ。秘密 (キーチェーン) は、名前だけ
           "vars": dict(kv.split("=", 1) for kv in os.environ.get("RUN_VARS", "").split("\x1f") if "=" in kv),
           "secrets": os.environ.get("RUN_SECRETS", "").split()}
    tmp = runs / f".{rid}.tmp"
    tmp.write_text(json.dumps(rec, ensure_ascii=False, indent=2), encoding="utf-8"); os.chmod(tmp, 0o600)
    tmp.replace(runs / f"{rid}.json")


def load_all(sd):
    runs = Path(sd) / "runs"; out = []
    for f in sorted(runs.glob("*.json")):
        try: out.append(json.loads(f.read_text(encoding="utf-8")))
        except Exception: pass
    return out


def fmt(s): return f"{s // 60}:{s % 60:02d}"
def when(t): return time.strftime("%m/%d %H:%M", time.localtime(t))
MARK = {"ok": "成功", "fail": "失敗", "timeout": "時間切れ", "stopped": "中断"}


def cmd_list(sd, n=10):
    rs = load_all(sd)[-n:][::-1]
    if not rs: print("  (記録はありません)"); return
    for r in rs:
        sha = r["git"].get("quarkusdroneshop-ansible", {})
        print(f"  {r['id']}  {when(r['started'])}  {MARK.get(r['result'], r['result']):<4} {fmt(r['seconds']):>6}  "
              f"{r['command']} {' '.join(r['args'])}  [{sha.get('sha', '-')}{'*' if sha.get('dirty') else ''}]")


def find(sd, rid):
    f = Path(sd) / "runs" / f"{rid}.json"
    return json.loads(f.read_text(encoding="utf-8")) if SAFE_ID.match(rid) and f.exists() else None


def cmd_show(sd, rid):
    r = find(sd, rid)
    if not r: print(f"記録がありません: {rid}"); return 1
    print(f"{r['id']}  {when(r['started'])}  {MARK.get(r['result'], r['result'])} (rc={r['rc']}, {fmt(r['seconds'])})")
    print(f"  コマンド: droneshop.sh {r['command']} {' '.join(r['args'])}   サイト: {' '.join(r['sites']) or '-'}")
    for name, g in r["git"].items():
        print(f"  Git: {name:<28} {g['sha']}{' (未コミットの変更あり)' if g['dirty'] else ''}  [{g['branch']}]")
    for k, v in r["vars"].items(): print(f"  変数: {k}={v}")
    if r["secrets"]: print("  秘密 (名前だけ): " + " ".join(r["secrets"]))
    for s in r["stages"]: print(f"  {s['stage']:<18} {s['site']:<3} {MARK.get(s['state'], s['state']):<4} {fmt(s['seconds'])}")
    return 0


def cmd_compare(sd, a=None, b=None):
    rs = load_all(sd)
    if a is None:
        if len(rs) < 2: print("比べる記録が 2 件ありません"); return 1
        ra, rb = rs[-2], rs[-1]
    else:
        ra, rb = find(sd, a), find(sd, b)
        if not ra or not rb: print("記録がありません"); return 1
    print(f"前: {ra['id']} ({MARK.get(ra['result'])}, {fmt(ra['seconds'])})   後: {rb['id']} ({MARK.get(rb['result'])}, {fmt(rb['seconds'])})")
    diff = 0
    for name in sorted(set(ra["git"]) | set(rb["git"])):
        ga, gb = ra["git"].get(name, {}), rb["git"].get(name, {})
        if (ga.get("sha"), ga.get("dirty")) != (gb.get("sha"), gb.get("dirty")):
            diff += 1; print(f"  Git {name}: {ga.get('sha', '-')}{'*' if ga.get('dirty') else ''} → {gb.get('sha', '-')}{'*' if gb.get('dirty') else ''}")
    if ra["args"] != rb["args"] or ra["command"] != rb["command"]:
        diff += 1; print(f"  引数: {ra['command']} {' '.join(ra['args'])} → {rb['command']} {' '.join(rb['args'])}")
    for k in sorted(set(ra["vars"]) | set(rb["vars"])):
        if ra["vars"].get(k) != rb["vars"].get(k):
            diff += 1; print(f"  変数 {k}: {ra['vars'].get(k, '(なし)')} → {rb['vars'].get(k, '(なし)')}")
    ta = {(s["stage"], s["site"]): s for s in ra["stages"]}; tb = {(s["stage"], s["site"]): s for s in rb["stages"]}
    if ra["result"] != rb["result"]:
        diff += 1; print(f"  結果: {MARK.get(ra['result'])} → {MARK.get(rb['result'])}")
    for k in tb:
        if k not in ta and tb[k]["state"] != "ok":
            diff += 1; print(f"  ステージ {k[0]}/{k[1]}: (前は実行なし) → {MARK.get(tb[k]['state'], tb[k]['state'])}")
        if k in ta and ta[k]["state"] != tb[k]["state"]:
            diff += 1; print(f"  ステージ {k[0]}/{k[1]}: {MARK.get(ta[k]['state'])} → {MARK.get(tb[k]['state'])}")
    slow = sorted(((tb[k]["seconds"] - ta[k]["seconds"], k) for k in tb if k in ta), reverse=True)[:3]
    for d, k in slow:
        if abs(d) >= 10: print(f"  時間 {k[0]}/{k[1]}: {fmt(ta[k]['seconds'])} → {fmt(tb[k]['seconds'])} ({'+' if d >= 0 else '-'}{abs(d)} 秒)")
    if not diff: print("  差はありません (Git・引数・変数・結果が同じ)")
    return 0


def delete_one(sd, rid):
    if not SAFE_ID.match(rid): return 0
    sd = Path(sd); n = 0
    for f in [sd / "runs" / f"{rid}.json", sd / "logs" / f"{rid}.stages", sd / "logs" / f"{rid}.verify", *sorted((sd / "logs").glob(f"{rid}-*.log"))]:
        if f.exists(): f.unlink(); n += 1
    return n


def main(argv):
    if len(argv) < 3: print(__doc__); return 2
    op, sd = argv[1], argv[2]; rest = argv[3:]
    if op == "write": cmd_write(sd, rest[0], rest[1], rest[2], rest[3], rest[4:]); return 0
    if op == "list": cmd_list(sd, int(rest[0]) if rest else 10); return 0
    if op == "show": return cmd_show(sd, rest[0] if rest else "")
    if op == "compare": return cmd_compare(sd, *(rest[:2] if len(rest) >= 2 else []))
    if op == "delete":
        total = 0
        for rid in rest:
            if find(sd, rid) is None and not SAFE_ID.match(rid): print(f"不正な id: {rid}"); return 1
            k = delete_one(sd, rid); total += k
            print(f"  {'削除しました' if k else '記録がありません'}: {rid}" + (f" (ファイル {k} 個)" if k else ""))
        return 0
    if op == "prune":
        keep = int(rest[0]); rs = load_all(sd); old = rs[:-keep] if keep > 0 else rs
        for r in old: delete_one(sd, r["id"])
        print(f"  新しい {keep} 件を残して、{len(old)} 件を削除しました"); return 0
    if op == "clear":
        rs = load_all(sd)
        for r in rs: delete_one(sd, r["id"])
        print(f"  {len(rs)} 件を削除しました"); return 0
    print(__doc__); return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
