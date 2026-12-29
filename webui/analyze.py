"""droneshop.sh を読んで、画面の組み立てに使う情報 (マニフェスト) を作る。標準ライブラリだけ。実行はしない (ファイルを読むだけ)。

読めるのは、書式が決まっている所だけ:
  コマンド   先頭の使い方コメント (`#   ./droneshop.sh <名前> …  説明`) と、`case "$CMD" in` の分岐
  オプション 引数を読む `while … case "$1" in` の分岐と、使い方コメントの「共通オプション」
  ステージ   PLAN_UP / PLAN_DOWN / PLAN_STOP / PLAN_START の `ステージ:サイト` の並び
  設定変数   `: "${NAME:=既定}"` の行と、clusters.env.example の `#NAME=既定  # 説明`
約束事から外れた書き方は、見落とす。見つかったコマンドを、実行してよいかは、ここでは決めない (サーバー側の許可で決める)。
"""
import hashlib
import re
import time
from pathlib import Path

SECRETISH = re.compile(r"TOKEN|PASSWORD|PASSWD|SECRET|KEY|CREDENTIAL", re.I)
# 他サイトを指す値 (ASITE_… BSITE_…)。クラスタから自動で取得する
AUTO_VALUE = re.compile(r"(A|B|C|DH|F)SITE_")
DANGER = re.compile(r"down|delete|destroy|clear|restore|uninstall|prune|purge|wipe|reset|rotate|remove|drop|teardown", re.I)
INTERACTIVE = {"init", "keychain"}
SAFE = {"status", "verify", "overview", "preflight", "doctor", "stages", "help"}


def risk_of(name):
    """コマンド名から、危険度を決める。safe: 読み取りだけ / change: 変更する / danger: 破壊的になりうる (名前で判断。迷ったら、change か danger)"""
    if name in SAFE:
        return "safe"
    return "danger" if DANGER.search(name) else "change"


def _usage_lines(text):
    lines = text.splitlines()
    end = next((i for i, ln in enumerate(lines) if ln.startswith("set -")), len(lines))
    return lines[1:end]


def parse_commands(text):
    """使い方コメントの `#   ./droneshop.sh <名前> [引数]  説明` と、`case "$CMD" in` の分岐を合わせる"""
    out = {}
    for ln in _usage_lines(text):
        m = re.match(r"^#\s+\./droneshop\.sh\s+([a-z][a-z0-9-]*)\s*(.*)$", ln)
        if not m:
            continue
        name, rest = m.group(1), m.group(2).strip()
        parts = [p for p in re.split(r"\s{2,}", rest) if p]
        args, summary = ("", " ".join(parts)) if len(parts) <= 1 else (parts[0], " ".join(parts[1:]))
        out[name] = {"name": name, "args": args, "summary": summary, "inUsage": True, "inDispatch": False}
    start = re.search(r'^case "\$CMD" in\s*$', text, re.M)
    if start:
        body = text[start.end():]
        end = re.search(r"^esac\b", body, re.M)
        body = body[:end.start()] if end else body
        for m in re.finditer(r"^    ([a-z][a-z0-9-]*(?:\|[a-z][a-z0-9-]*)*)\)", body, re.M):
            for n in m.group(1).split("|"):
                out.setdefault(n, {"name": n, "args": "", "summary": "", "inUsage": False, "inDispatch": False})["inDispatch"] = True
    for c in out.values():
        c["risk"] = risk_of(c["name"])
        c["interactive"] = c["name"] in INTERACTIVE  # 対話の入力が要るもの (Runner では、標準入力を閉じるので、実行できない)
        c["runnable"] = c["inDispatch"] and not c["interactive"]  # 本体に分岐があり、対話が要らないものだけ
    return sorted(out.values(), key=lambda c: (not c["inUsage"], c["name"]))


def parse_options(text):
    """引数を読む分岐 (`--site) …; shift 2`) と、使い方コメントの説明"""
    desc = {}
    for ln in _usage_lines(text):
        m = re.match(r"^#\s{3}(-[^\s].*?)\s{2,}(.*)$", ln)
        if m:
            for f in re.findall(r"--?[A-Za-z][-A-Za-z0-9]*", m.group(1)):
                desc[f] = m.group(2).strip()
    out = []
    loop = re.search(r'^while \[ \$# -gt 0 \]; do\s*\n\s*case "\$1" in\s*$', text, re.M)
    if loop:
        body = text[loop.end():]
        end = re.search(r"^\s{4}esac\b", body, re.M)
        body = body[:end.start()] if end else body
        for m in re.finditer(r"^\s{8}(-[-A-Za-z0-9|]+)\)\s*(.*)$", body, re.M):
            flags = m.group(1).split("|")
            takes = "shift 2" in m.group(2)
            out.append({"flag": next((f for f in flags if f.startswith("--")), flags[0]), "aliases": flags, "takesValue": takes,
                        "summary": next((desc[f] for f in flags if f in desc), "")})
    return [o for o in out if o["flag"] not in ("-h", "--help")]


def parse_plans(text):
    plans = {}
    for m in re.finditer(r'^PLAN_(UP|DOWN|STOP|START)="([^"]*)"', text, re.M):
        plans.setdefault(m.group(1).lower(), [{"stage": s.split(":")[0], "sites": s.split(":", 1)[1] if ":" in s else "ALL"} for s in m.group(2).split()])
    return plans


def parse_vars(text, example_text=""):
    """設定変数。秘密らしい名前 (TOKEN・PASSWORD・KEY など) と SITE_* は、除く (サイト別の接続は、別の画面)。
    ASITE_* などの他サイトの接続先は、droneshop.sh がクラスタから自動で取得するので、画面には出さない"""
    found = {}
    for m in re.finditer(r'^:\s+"\$\{([A-Z][A-Z0-9_]*):=([^}]*)\}"(?:\s*#\s*(.*))?$', text, re.M):
        found[m.group(1)] = {"name": m.group(1), "default": m.group(2), "description": (m.group(3) or "").strip(), "source": "default"}
    for ln in example_text.splitlines():
        m = re.match(r"^#?([A-Z][A-Z0-9_]*)=(\S*|\"[^\"]*\")\s*(?:#\s*(.*))?$", ln)
        if m:
            d = found.setdefault(m.group(1), {"name": m.group(1), "default": "", "description": "", "source": "example"})
            if not d["description"] and m.group(3):
                d["description"] = m.group(3).strip()
            if d["source"] == "example":
                d["default"] = m.group(2).strip('"')
    return sorted((v for k, v in found.items() if not SECRETISH.search(k) and not AUTO_VALUE.match(k) and not k.startswith("SITE_")), key=lambda v: v["name"])


def analyze(script: Path, example: Path = None):
    ex = example.read_text(encoding="utf-8", errors="replace") if example and example.exists() else ""
    return analyze_bytes(script.read_bytes(), script.name, ex)


def analyze_bytes(raw: bytes, name: str, ex: str = ""):
    """ファイルの中身 (バイト列) を解析する。アップロードされたシェルも、これで読む (実行も保存もしない)"""
    text = raw.decode("utf-8", "replace")
    plans = parse_plans(text)
    return {"version": 1, "scriptSha256": hashlib.sha256(raw).hexdigest(), "analyzedAt": int(time.time()), "script": name,
            "commands": parse_commands(text), "options": parse_options(text), "plans": plans,
            "stages": [p["stage"] for p in plans.get("up", [])], "vars": parse_vars(text, ex)}


def diff(old, new):
    """採用済みのマニフェスト (old) と、いまの解析 (new) の差"""
    if not old:
        return {"first": True}
    out = {"first": False, "changed": old.get("scriptSha256") != new.get("scriptSha256")}
    for key, f in (("commands", lambda c: c["name"]), ("options", lambda o: o["flag"]), ("vars", lambda v: v["name"])):
        a, b = {f(x) for x in old.get(key, [])}, {f(x) for x in new.get(key, [])}
        out[key] = {"added": sorted(b - a), "removed": sorted(a - b)}
    a, b = old.get("stages", []), new.get("stages", [])
    out["stages"] = {"added": [s for s in b if s not in a], "removed": [s for s in a if s not in b],
                     "reordered": [s for s in b if s in a] != [s for s in a if s in b]}
    return out
