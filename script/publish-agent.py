#!/usr/bin/env python3
"""Runner のコンテナには podman が無いので、イメージの公開 (playbooks/publish-apps.yml) は Mac 側で実行する。

  serve   <dir>                                          Mac 側の受け付け役 (runner.sh start が起動する)
  request <dir> <apps> <console> <gangi> <yata> <check>  コンテナ側。依頼を置いて、ログを表示する

受け付けるのは「対象」「タグ」「確認だけか」の 3 つで、決まった playbook を実行する以外のことはしない。
"""
import json
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPS = ("console", "gangi", "yata")
TAG = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}")


def command(req):
    """依頼を検査して、実行するコマンドにする。おかしければ ValueError"""
    apps = req.get("apps")
    if not isinstance(apps, list) or not apps or any(a not in APPS for a in apps):
        raise ValueError("対象が不正です")
    argv = [os.environ.get("PUBLISH_ANSIBLE", "ansible-playbook"), str(ROOT / "playbooks" / "publish-apps.yml"),
            "-e", "apps=" + ",".join(apps)]
    for app in APPS:
        tag = req.get("tags", {}).get(app, "latest")
        if not isinstance(tag, str) or not TAG.fullmatch(tag):
            raise ValueError(f"{app} のタグが不正です")
        argv += ["-e", f"{app}_tag={tag}"]
    return argv + (["--check"] if req.get("check") is True else [])


def put(path, text):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def serve(d):
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(d, 0o700)
    beat = 0
    proc = None
    rid = ""
    log = None
    while True:
        beat += 1
        put(d / "heartbeat", str(beat))
        if proc is None and (d / "request.json").exists():
            try:
                req = json.loads((d / "request.json").read_text(encoding="utf-8"))
                (d / "request.json").unlink()
                rid = str(req.get("id", ""))
                if not re.fullmatch(r"[0-9a-f]{16}", rid):
                    raise ValueError("依頼の形式が不正です")
                (d / "cancel").unlink(missing_ok=True)
                log = open(d / f"{rid}.log", "wb")
                proc = subprocess.Popen(command(req), cwd=ROOT, stdin=subprocess.DEVNULL, stdout=log,
                                        stderr=subprocess.STDOUT, start_new_session=True)
            except (OSError, ValueError, AttributeError) as e:
                (d / "request.json").unlink(missing_ok=True)
                if re.fullmatch(r"[0-9a-f]{16}", rid):
                    put(d / f"{rid}.log", f"{e}\n")
                    put(d / f"{rid}.result", "1")
                proc = None
        if proc is not None:
            if (d / "cancel").exists() and proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
            if proc.poll() is not None:
                log.close()
                put(d / f"{rid}.result", str(proc.returncode))
                proc = None
        time.sleep(1)


def alive(d):
    # ファイルの時刻は使わない (Podman の VM の時計がずれる)。数が進むかを見る
    def read():
        try:
            return (d / "heartbeat").read_text()
        except OSError:
            return ""
    first = read()
    for _ in range(8):
        time.sleep(0.5)
        if read() != first:
            return True
    return False


def request(d, apps, console, gangi, yata, check):
    if not alive(d):
        print("Mac 側の受け付け役が動いていません。Mac の端末で ./runner.sh restart を実行してください", file=sys.stderr)
        return 1
    rid = os.urandom(8).hex()
    req = {"id": rid, "apps": apps.split(","), "tags": {"console": console, "gangi": gangi, "yata": yata},
           "check": check == "1"}

    def cancel(*_):
        put(d / "cancel", rid)
        sys.exit(1)
    signal.signal(signal.SIGTERM, cancel)
    signal.signal(signal.SIGINT, cancel)
    put(d / "request.json", json.dumps(req))
    log, result, seen = d / f"{rid}.log", d / f"{rid}.result", 0
    print("Mac 側で実行します。ビルドの出力は、終わってからまとめて表示します", flush=True)
    while True:
        done = result.exists()
        if log.exists():
            with open(log, "rb") as f:
                f.seek(seen)
                data = f.read()
            seen += len(data)
            sys.stdout.write(data.decode("utf-8", "replace"))
            sys.stdout.flush()
        if done:
            rc = int(result.read_text() or 1)
            log.unlink(missing_ok=True)
            result.unlink(missing_ok=True)
            return rc
        time.sleep(1)


if __name__ == "__main__":
    mode, directory = sys.argv[1], Path(sys.argv[2])
    sys.exit(serve(directory) if mode == "serve" else request(directory, *sys.argv[3:8]))
