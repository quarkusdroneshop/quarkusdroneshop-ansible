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
    if "A" in apis and _setting(conf, "TOPOLOGY") == "single":
        apis |= {"B", "C", "DH"}  # single は、B・C・DH も A の接続先を使う
    selected = [s for s in ALL_SITES if (s in sites if sites else not apis or s in apis)]
    keycloak = _setting(conf, "KEYCLOAK_SITES") or "A B C DH"  # droneshop.sh の既定と同じ
    names = [name for name, _ in entries]
    skip = re.search(r'^SINGLE_SKIP_STAGES="([^"]*)"', body, re.M)
    skipped = set(skip.group(1).split()) if skip and _setting(conf, "TOPOLOGY") == "single" else set()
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
        if name not in skipped:
            steps.extend((name, s) for s in targets)
    return steps


def parallel_stages(config):
    """サイトを並行して実行するステージ (droneshop.sh の PARALLEL / PARALLEL_STAGES)"""
    try:
        conf = Path(config).read_text(encoding="utf-8")
    except OSError:
        return set()
    if _setting(conf, "PARALLEL") != "1":
        return set()
    # single で並行する platform と cicd は、最初のサイトを先に済ませるので、順番として数える
    if _setting(conf, "TOPOLOGY") == "single":
        return set()
    # 最初のサイトを先に済ませるステージ (platform) は、順番として数える (目安は、長めに出る)
    stages = set((_setting(conf, "PARALLEL_STAGES") or "monitoring operators disk platform skupper-issue cicd factory-prepare").split())
    return stages - set((_setting(conf, "PARALLEL_FIRST_STAGES") or "platform").split())


def total(steps, past, parallel=()):
    """(実績がある分の合計秒, 実績がないステップの数)。並行するステージは、いちばん長いサイトの分。"""
    seconds, unknown, longest = 0, 0, {}
    for step in steps:
        if step not in past:
            unknown += 1
        elif step[0] in parallel:
            longest[step[0]] = max(longest.get(step[0], 0), past[step])
        else:
            seconds += past[step]
    return int(seconds + sum(longest.values())), unknown


def remaining(steps, past, number, stage, site, elapsed, parallel=(), done=()):
    """実行中の番号 (1 始まり) と経過秒から、残りの秒を出す。計画と合わなければ None。done は、並行中のステージで終わったサイト。"""
    if not 0 < number <= len(steps) or steps[number - 1] != (stage, site):
        return None
    if stage in parallel:
        same = [i for i, step in enumerate(steps) if step[0] == stage]
        running = [steps[i] for i in same if steps[i][1] not in done]
        after = same[-1] + 1
    else:
        running, after = [(stage, site)], number
    rest, unknown = total(steps[after:], past, parallel)
    known = [past[step] for step in running if step in past]
    unknown += len(running) - len(known)
    if known:
        rest += int(max(0, max(known) - elapsed))
    return {"seconds": rest, "unknown": unknown, "over": bool(known) and elapsed > max(known)}
