"""所要時間の目安。過去に成功したステージ (runs/*.json) の、ステージ × サイトごとの中央値を使う。"""
import json
import re
from pathlib import Path
from statistics import median

ALL_SITES = ("A", "B", "C", "DH", "F")


def history(base):
    """(ステージ, サイト) → 秒の中央値。直近 10 回まで。"""
    seen = {}
    for f in sorted((Path(base) / "runs").glob("*.json"), reverse=True):
        try:
            rec = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        for st in rec.get("stages", []):
            if st.get("state") != "ok":
                continue
            values = seen.setdefault((st["stage"], st["site"]), [])
            if len(values) < 10:
                values.append(st["seconds"])
    return {key: median(values) for key, values in seen.items()}


def _setting(text, name):
    m = re.search(rf'^\s*(?:export\s+)?{name}=(?:"([^"]*)"|\'([^\']*)\'|([^\s#]*))', text, re.M)
    return next((g for g in m.groups() if g is not None), "") if m else ""


def plan(script, config, sites=(), stages=(), from_here=False):
    """droneshop.sh の up が実行する (ステージ, サイト) の並び。run_plan と同じ規則。"""
    body = Path(script).read_text(encoding="utf-8")
    try:
        conf = Path(config).read_text(encoding="utf-8")
    except OSError:
        conf = ""
    m = re.search(r'^PLAN_UP="([^"]*)"', body, re.M)
    entries = [e.split(":", 1) for e in m.group(1).split()] if m else []
    apis = {s for s in ALL_SITES if _setting(conf, f"SITE_{s}_API")}
    selected = [s for s in ALL_SITES if (s in sites if sites else not apis or s in apis)]
    keycloak = _setting(conf, "KEYCLOAK_SITES") or "A B C DH"  # droneshop.sh の既定と同じ
    names = [name for name, _ in entries]
    if from_here and stages:
        first = min((names.index(s) for s in stages if s in names), default=0)
        entries = entries[first:]
    elif stages:
        entries = [e for e in entries if e[0] in stages]
    steps = []
    for name, spec in entries:
        if spec == "ALL":
            targets = selected
        else:
            wanted = re.split(r"[ ,]+", keycloak) if spec == "KC" else spec.split(",")
            targets = [s for s in wanted if s in selected]
        steps.extend((name, s) for s in targets)
    return steps


def total(steps, past):
    """(実績がある分の合計秒, 実績がないステップの数)"""
    known = [past[step] for step in steps if step in past]
    return int(sum(known)), len(steps) - len(known)


def remaining(steps, past, number, stage, site, elapsed):
    """実行中の番号 (1 始まり) と経過秒から、残りの秒を出す。計画と合わなければ None。"""
    if not 0 < number <= len(steps) or steps[number - 1] != (stage, site):
        return None
    rest, unknown = total(steps[number:], past)
    current = past.get((stage, site))
    if current is None:
        unknown += 1
    else:
        rest += int(max(0, current - elapsed))
    return {"seconds": rest, "unknown": unknown, "over": current is not None and elapsed > current}
