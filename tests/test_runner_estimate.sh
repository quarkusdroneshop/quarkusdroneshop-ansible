#!/usr/bin/env bash
# runner の所要時間の目安: 実行する並びが droneshop.sh と同じで、実績の中央値から出すことを試す。
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'command rm -rf "$W"' EXIT
ROOT="$ROOT" W="$W" python3 -I - <<'PY'
import json, os, re, subprocess, sys
from pathlib import Path
root, w = Path(os.environ["ROOT"]), Path(os.environ["W"])
sys.path.insert(0, str(root / "webui"))
import estimate
ok = ng = 0
def check(name, cond):
    global ok, ng
    ok, ng = ok + bool(cond), ng + (not cond)
    print(("  OK   " if cond else "  NG   ") + name)

(w / "runs").mkdir()
def record(i, stages):
    (w / "runs" / f"{i}.json").write_text(json.dumps({"stages": [dict(zip(("stage", "site", "state", "seconds"), s)) for s in stages]}))
record(1, [("disk", "A", "ok", 10)])
record(2, [("disk", "A", "ok", 30), ("disk", "B", "fail", 999)])
record(3, [("disk", "A", "ok", 20), ("login", "A", "ok", 2)])
past = estimate.history(w)
check("成功した実績の中央値", past[("disk", "A")] == 20)
check("失敗した実績は使わない", ("disk", "B") not in past)

script, conf = root / "droneshop.sh", w / "clusters.env"
conf.write_text("".join(f"SITE_{x}_API=https://api.ocp.{x.lower()}.example.com:6443\n" for x in ("A", "B", "C", "DH")))
(w / "bin").mkdir()
(w / "bin" / "oc").write_text('#!/bin/bash\ncase "$*" in "whoami --show-server") echo x ;; whoami) echo u ;; esac\nexit 0\n')
(w / "bin" / "oc").chmod(0o755)
def shown(sites, extra):
    """droneshop.sh の dry-run が出す見出しの並び"""
    env = {**os.environ, "PATH": f"{w / 'bin'}:{os.environ['PATH']}", "DRONESHOP_STATE_DIR": str(w / "state")}
    out = subprocess.run(["bash", str(script), "up", "--dry-run", "--site", ",".join(sites), *extra, "--config", str(conf)], env=env,
                         capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=600).stdout
    return re.findall(r"━━ \[([^\]]+)\] site=(\S+) \(", re.sub(r"\x1b\[[0-9;]*m", "", out))
for label, sites, stages, frm, extra in (
        ("全ステージ", ["A", "B", "C", "DH"], [], False, []),
        ("keycloak だけ", ["A", "DH"], ["keycloak"], False, ["--only", "keycloak"]),
        ("automation から最後まで", ["A", "B"], ["automation"], True, ["--from", "automation"])):
    mine, theirs = estimate.plan(script, conf, sites, stages, frm), shown(sites, extra)
    check(f"並びが droneshop.sh と同じ: {label}", mine == theirs and mine)
    if mine != theirs: print("     見積もりだけ:", [x for x in mine if x not in theirs], "本体だけ:", [x for x in theirs if x not in mine], len(mine), len(theirs))

steps = [("login", "A"), ("disk", "A"), ("disk", "B")]
check("合計と、実績がない件数", estimate.total(steps, past) == (22, 1))
check("残り = 後のステップ + 実行中の残り", estimate.remaining(steps, past, 1, "login", "A", 1) == {"seconds": 21, "unknown": 1, "over": False})
check("目安を超えたら印を付ける", estimate.remaining(steps, past, 2, "disk", "A", 50) == {"seconds": 0, "unknown": 1, "over": True})
check("計画と合わなければ出さない", estimate.remaining(steps, past, 2, "gpu", "DH", 0) is None)
print(f"結果: {ok} 件 OK / {ng} 件 NG")
sys.exit(1 if ng else 0)
PY
