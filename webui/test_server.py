import json
import os
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

W = Path(tempfile.mkdtemp())
(W / "fake.sh").write_text('PLAN_UP="login:ALL cicd:A"\necho "args: $*"\necho "Domain Token: sha256~abcDEF123"\n'
                           'case "$*" in *--site\\ DH*) sleep 30 ;; esac\nread -r x || echo "no stdin"\n')
(W / "clusters.env").write_text('# メモ\nSITES="A B"\nSITE_A_API=https://api.ocp.old.example.com:6443\nSITE_A_TOKEN=sha256~secret-value\nDISK_SIZE_GB=250\nOTHER=keep\n')
(W / "bin").mkdir()
(W / "bin" / "aws").write_text('#!/bin/bash\nif sed -n "/^\\[$4\\]/,/^\\[.*\\]\\$/p" "$AWS_SHARED_CREDENTIALS_FILE" | grep -q GOODSECRET; then echo \'{"Account":"123456789012","Arn":"arn:aws:iam::123456789012:user/x"}\'; else echo "An error occurred (InvalidClientTokenId): bad key AKIAABCDEFGHIJKLMNOP" >&2; exit 254; fi\n')
(W / "bin" / "aws").chmod(0o755)
(W / "bin" / "oc").write_text('#!/bin/bash\ncase "$*" in whoami) [ -f "$KUBECONFIG" ] && grep -q expired "$KUBECONFIG" && { echo "error: You must be logged in (token expired)" >&2; exit 1; }; echo demo;; login*) pw=""; case "$*" in *"-u "*) read -r pw ;; esac; case "$* $pw" in *goodtoken*|*goodpass*) echo ok-config > "$KUBECONFIG";; *) echo "error: invalid $pw $*" >&2; exit 1;; esac;; "whoami --show-server") echo "${FAKE_SERVER:-https://api.ocp.new.example.com:6443}";; esac\n')
(W / "bin" / "oc").chmod(0o755)
(W / "source.env").write_text("# source.env\nAMQ_STREAMS=y\nDEBUG=-vCLUSTER_DOMAIN_NAME=ocp.x.example.com\nTOKEN=sha256~tok-secret\n")
os.environ.update(DRONESHOP_SOURCE_ENV=str(W / "source.env"), PATH=f"{W / 'bin'}:{os.environ['PATH']}", AWS_SHARED_CREDENTIALS_FILE=str(W / "aws-credentials"), DRONESHOP_CONFIG=str(W / "clusters.env"), DRONESHOP_SCRIPT=str(W / "fake.sh"), DRONESHOP_STATE_DIR=str(W / "state"))
import server
import estimate  # noqa: E402


class ServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), server.Handler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.httpd.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()

    def call(self, path, body=None, headers=None):
        h = {"X-Droneshop-UI": "1"} if headers is None else headers
        data = None if body is None else json.dumps(body).encode()
        try:
            with urllib.request.urlopen(urllib.request.Request(self.url + path, data=data, headers=h)) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())

    def wait(self):
        for _ in range(100):
            run = self.call("/api/runs")[1]["runs"][0]
            if run["status"] != "running":
                return run
            time.sleep(0.05)
        self.fail("終わりません")

    def test_login(self):
        state = W / "state"
        state.mkdir(exist_ok=True)
        before = (W / "clusters.env").read_text()
        (W / "clusters.env").write_text("SITES=\"A B\"\nSITE_A_API=https://api.ocp.new.example.com:6443\nSITE_B_API=https://api.ocp.new.example.com:6443\n")
        self.addCleanup((W / "clusters.env").write_text, before)
        self.addCleanup(lambda: [(state / n).unlink(missing_ok=True) for n in ("kubeconfig-A", "kubeconfig-B", "expected-servers")])
        kc = state / "kubeconfig-A"
        kc.write_text("previous")
        # 失敗: いまの kubeconfig は変えない。入力した値は、応答に出さない
        for req in ({"method": "token", "token": "badtoken-secret"}, {"method": "password", "user": "admin", "password": "bad-secret-pw"}):
            status, j = self.call("/api/login", {"site": "A", **req})
            self.assertEqual((status, j["ok"]), (200, False))
            self.assertNotIn("secret", json.dumps(j))
            self.assertEqual(kc.read_text(), "previous")
        for req, site in (({"method": "token", "token": "sha256~goodtoken"}, "A"), ({"method": "password", "user": "admin", "password": "goodpass"}, "B")):
            status, j = self.call("/api/login", {"site": site, **req})
            self.assertEqual((status, j["ok"], j["user"]), (200, True, "demo"), j)
            f = state / f"kubeconfig-{site}"
            self.assertEqual(f.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("good", f.read_text().replace("ok-config", ""))
        self.assertEqual(list(state.glob(".kubeconfig-*")), [])
        for f in state.rglob("*"):  # 入力した値は、どこにも残らない
            if f.is_file():
                self.assertNotIn("goodpass", f.read_text(errors="replace"))
                self.assertNotIn("goodtoken", f.read_text(errors="replace"))
        # 接続先の記録が違うときは、確認を求める
        store = state / "expected-servers"
        key = os.path.join(os.path.realpath(state), "kubeconfig-A")
        store.write_text(f"/other\thttps://x:6443\n{key}\thttps://api.ocp.old.example.com:6443\n")
        req = {"site": "A", "method": "token", "token": "sha256~goodtoken"}
        j = self.call("/api/login", req)[1]
        self.assertEqual(j["confirmCluster"]["recorded"], "https://api.ocp.old.example.com:6443")
        self.assertTrue(self.call("/api/login", {**req, "acceptClusterChange": True})[1]["ok"])
        self.assertIn(f"{key}\thttps://api.ocp.new.example.com:6443", store.read_text())
        self.assertIn("/other\thttps://x:6443", store.read_text())

    def test_login_rejects(self):
        good = {"site": "A", "method": "token", "token": "sha256~goodtoken"}
        for bad in ({"site": "Z"}, {"method": "x"}, {"token": "--config=/x"}, {"token": "a b c d e f g h"},
                    {"method": "password", "user": "-x", "password": "p"}, {"method": "password", "user": "u", "password": "a\nb"}):
            self.assertEqual(self.call("/api/login", {**good, **bad})[0], 400, bad)
        # ほかのサイトからの書き込みは断る
        for h in ({}, {"X-Droneshop-UI": "1", "Origin": "https://evil.example"}, {"X-Droneshop-UI": "1", "Host": "evil.example"}):
            self.assertEqual(self.call("/api/login", good, headers=h)[0], 403)

    def test_publish_dry_run(self):
        # quay.io への公開は取り消せないので、明示的に dryRun: false のときだけ実行する
        self.assertEqual(server.build_args({"command": "publish-apps"}), ["publish-apps", "--dry-run"])
        self.assertEqual(server.build_args({"command": "publish-apps", "dryRun": True}), ["publish-apps", "--dry-run"])
        self.assertEqual(server.build_args({"command": "publish-apps", "dryRun": False}), ["publish-apps"])

    def test_args(self):
        self.assertEqual(server.build_args({"command": "up", "sites": ["A"], "stages": ["cicd"]}),
                         ["up", "--site", "A", "--only", "cicd", "--dry-run"])
        self.assertEqual(server.build_args({"command": "up", "stages": ["cicd", "login"], "fromHere": True, "dryRun": False}),
                         ["up", "--from", "login"])  # いちばん上のチェックから最後まで
        for bad in ({"command": "down"}, {"command": "up", "sites": ["A;rm"]}, {"command": "up", "stages": ["x"]}):
            with self.assertRaises(ValueError):
                server.build_args(bad)

    def test_run_masks_and_has_no_stdin(self):
        status, meta = self.call("/api/runs", {"command": "status"})
        self.assertEqual(status, 201)
        self.assertEqual(self.wait()["status"], "ok")
        text = self.call(f"/api/runs/{meta['id']}/log")[1]["text"]
        self.assertIn("args: status", text)
        self.assertIn("no stdin", text)
        self.assertNotIn("abcDEF123", text)

    def test_single_template(self):
        t = {t["id"]: t for t in server.templates()}
        self.assertNotIn("one-site", t)
        self.assertEqual(t["single-all"]["topology"], "single")
        self.assertEqual(t["single-all"]["sites"], ["A", "B", "C", "DH"])

    def test_template_vars(self):
        self.assertTrue(any(t["id"] == "from-stage" for t in server.templates()))
        ok = {"command": "up", "template": "from-stage", "vars": {"STAGE_TIMEOUT": "1800"}}
        self.assertEqual(server.build_vars(ok), {"STAGE_TIMEOUT": "1800"})
        for bad in ({"template": "from-stage", "vars": {"STAGE_TIMEOUT": "9"}},   # 選択肢にない
                    {"template": "from-stage", "vars": {"PATH": "x"}},           # 定義にない名前
                    {"template": "nothing", "vars": {"A": "1"}},
                    {"template": "from-stage", "vars": {"STAGE_TIMEOUT": "1800\n"}}):
            with self.assertRaises(ValueError):
                server.build_vars(bad)
        status, meta = self.call("/api/runs", {**ok, "dryRun": True})
        self.assertEqual(status, 201)
        run = self.wait()
        self.assertEqual(run["req"]["vars"], {"STAGE_TIMEOUT": "1800"})  # 「同じ条件で実行」のために、条件を残す
        self.assertEqual(self.call("/api/runs", {"command": "overview"})[0], 201); self.wait()

    def test_save_and_delete_template(self):
        body = {"name": "B だけ", "command": "up", "sites": ["B"], "stages": ["cicd"], "fromHere": True, "dryRun": False,
                "template": "from-stage", "vars": {"STAGE_TIMEOUT": "7200"}}
        status, t = self.call("/api/templates", body)
        self.assertEqual(status, 201)
        got = next(x for x in self.call("/api/meta")[1]["templates"] if x["id"] == t["id"])
        self.assertTrue(got["user"] and got["sites"] == ["B"] and got["fromHere"] and got["dryRun"] is False)
        self.assertEqual(got["vars"][0]["default"], "7200")  # 入力値が、次回の既定になる
        for bad in ({**body, "name": ""}, {**body, "sites": ["Z"]}, {**body, "vars": {"STAGE_TIMEOUT": "5"}}):
            self.assertEqual(self.call("/api/templates", bad)[0], 400)
        self.assertEqual(self.call("/api/templates/from-stage/delete", {})[0], 400)  # 付属のものは消せない
        self.assertEqual(self.call(f"/api/templates/{t['id']}/delete", {})[0], 200)
        self.assertFalse(any(x["id"] == t["id"] for x in self.call("/api/meta")[1]["templates"]))

    def test_single_topology(self):
        script = Path(__file__).resolve().parent.parent / "droneshop.sh"
        with tempfile.TemporaryDirectory() as d:
            conf = Path(d) / "clusters.env"
            conf.write_text("PARALLEL=1\n", encoding="utf-8")
            server.write_config({"TOPOLOGY": "single"}, path=conf)
            self.assertIn("TOPOLOGY=single", conf.read_text(encoding="utf-8"))
            steps = {name for name, _ in estimate.plan(script, conf)}
            self.assertIn("skupper-link", steps)
            self.assertIn("cicd", steps)
            self.assertIn("console", steps)
            self.assertIn("aiagent", steps)
            self.assertEqual(estimate.parallel_stages(conf), set())
            with self.assertRaises(ValueError):
                server.write_config({"TOPOLOGY": "bogus"}, path=conf)

    def test_config_edit(self):
        body = self.call("/api/config")[1]
        self.assertEqual(body["values"]["SITE_A_API"], "https://api.ocp.old.example.com:6443")
        self.assertNotIn("sha256~secret-value", json.dumps(body))  # 秘密は、読んでも返さない
        self.assertNotIn("SITE_A_TOKEN", body["values"])
        status, r = self.call("/api/config", {"set": {"SITE_A_API": "https://api.ocp.new.example.com:6443", "DISK_SIZE_GB": "300", "APPS_B": "qdca10 inventory"}})
        self.assertEqual(status, 200)
        text = (W / "clusters.env").read_text()
        self.assertIn("SITE_A_API=https://api.ocp.new.example.com:6443", text)
        self.assertIn('APPS_B="qdca10 inventory"', text)  # 無かった設定は、追記する
        for keep in ("# メモ", "SITE_A_TOKEN=sha256~secret-value", "OTHER=keep", 'SITES="A B"'):
            self.assertIn(keep, text)  # ほかの行は、そのまま
        self.assertIn("DISK_SIZE_GB=250", (W / "clusters.env.bak").read_text())  # 変更前を残す
        self.assertEqual(oct((W / "clusters.env").stat().st_mode & 0o777), "0o600")
        for bad in ({"SITE_A_TOKEN": "x"}, {"OTHER": "x"}, {"SITE_A_API": "http://x"}, {"SITE_A_API": "https://a b:1"},
                    {"DISK_SIZE_GB": "9;rm -rf"}, {"SITES": "A Z"}, {"ENABLE_GPU": "yes"}):
            self.assertEqual(self.call("/api/config", {"set": bad})[0], 400)
        self.assertEqual(self.call("/api/config", {"set": {}})[0], 400)

    def test_aws_save_and_check(self):
        good = {"site": "A", "accessKeyId": "AKIAIOSFODNN7EXAMPLE", "secretAccessKey": "GOODSECRET" + "x" * 30}
        status, r = self.call("/api/aws", good)
        self.assertEqual((status, r["ok"], r["account"]), (200, True, "123456789012"))
        self.assertNotIn("GOODSECRET", json.dumps(r))  # 応答に Secret は無い
        cred = W / "aws-credentials"
        self.assertIn("GOODSECRET", cred.read_text())
        self.assertEqual(oct(cred.stat().st_mode & 0o777), "0o600")
        self.assertIn("SITE_A_AWS_PROFILE=droneshop-asite", (W / "clusters.env").read_text()) if "droneshop-asite" in (W / "clusters.env").read_text() else self.assertIn("SITE_A_AWS_PROFILE=droneshop-a", (W / "clusters.env").read_text())
        cfg = self.call("/api/config")[1]
        self.assertNotIn("GOODSECRET", json.dumps(cfg))
        self.assertEqual(cfg["aws"]["A"]["keyId"], "AKIA…MPLE")
        self.assertTrue(cfg["aws"]["A"]["hasSecret"])
        self.assertTrue(self.call("/api/aws/check", {"site": "A"})[1]["ok"])
        bad = {"site": "B", "accessKeyId": "AKIAABCDEFGHIJKLMNOP", "secretAccessKey": "w" * 40}
        r = self.call("/api/aws", bad)[1]
        self.assertFalse(r["ok"])
        self.assertNotIn("AKIAABCDEFGHIJKLMNOP", r["error"])  # エラー文のキーは伏せる
        for evil in ({**good, "site": "Z"}, {**good, "accessKeyId": "a b"}, {**good, "secretAccessKey": "short"}):
            self.assertEqual(self.call("/api/aws", evil)[0], 400)

    def test_login_status(self):
        self.call("/api/config", {"set": {"SITE_A_API": "https://api.ocp.new.example.com:6443", "SITE_C_API": ""}})
        self.assertEqual(self.call("/api/login-status/C")[1], {"site": "C", "configured": False})  # 空のサイトは使わない
        r = self.call("/api/login-status/A")[1]
        self.assertEqual((r["ok"], r["error"]), (False, "まだログインしていません"))
        kc = W / "state" / "kubeconfig-A"
        kc.write_text("ok")
        r = self.call("/api/login-status/A")[1]
        self.assertEqual((r["ok"], r["user"]), (True, "demo"))
        self.call("/api/config", {"set": {"SITE_A_API": "https://api.ocp.other.example.com:6443"}})
        r = self.call("/api/login-status/A")[1]
        self.assertFalse(r["ok"]); self.assertIn("別のクラスター", r["error"])  # API URL と、ログイン先が違う
        self.call("/api/config", {"set": {"SITE_A_API": "https://api.ocp.new.example.com:6443"}})
        kc.write_text("expired")
        self.assertIn("ログインが切れています", self.call("/api/login-status/A")[1]["error"])
        self.assertEqual(self.call("/api/login-status/Z")[0], 400)

    def test_source_env(self):
        body = self.call("/api/config")[1]["source"]
        self.assertEqual(body["values"]["AMQ_STREAMS"], "y")
        self.assertNotIn("tok-secret", json.dumps(self.call("/api/config")[1]))   # TOKEN は、読まない・返さない
        self.assertNotIn("CLUSTER_DOMAIN_NAME", json.dumps(body["vars"]))
        self.assertEqual(self.call("/api/source-env", {"set": {"DEBUG": "-vv", "CONFIGURE_POSTGRES": "n"}})[0], 200)
        text = (W / "source.env").read_text()
        self.assertIn("DEBUG=-vv\n", text)
        self.assertIn("CLUSTER_DOMAIN_NAME=ocp.x.example.com\n", text)  # つながっていた行を、直す
        self.assertIn("TOKEN=sha256~tok-secret", text)                    # ほかの行は、そのまま
        self.assertIn("CONFIGURE_POSTGRES=n", text)
        self.assertIn("DEBUG=-vCLUSTER_DOMAIN_NAME", (W / "source.env.bak").read_text())
        for bad in ({"TOKEN": "x"}, {"CLUSTER_DOMAIN_NAME": "x"}, {"DEBUG": "-v rm"}, {"AMQ_STREAMS": "yes"}, {"DELETE_DEPLOYMENT": "1"}):
            self.assertEqual(self.call("/api/source-env", {"set": bad})[0], 400)

    def seed_result(self, tag="20261224-120000-111"):
        base = W / "state"
        (base / "runs").mkdir(parents=True, exist_ok=True)
        (base / "logs").mkdir(parents=True, exist_ok=True)
        old = {"id": "20261224-110000", "started": 1, "finished": 2, "seconds": 100, "command": "up", "args": [], "sites": ["A"], "result": "ok", "rc": 0,
               "stages": [{"stage": "login", "site": "A", "state": "ok", "seconds": 5}], "git": {"quarkusdroneshop-ansible": {"sha": "aaa1111", "branch": "m", "dirty": False}},
               "tag": "", "verify": [], "vars": {}, "secrets": []}
        new = {**old, "id": "20261224-120000", "seconds": 200, "result": "fail", "rc": 1, "tag": tag, "sites": ["A", "B"],
               "git": {"quarkusdroneshop-ansible": {"sha": "bbb2222", "branch": "m", "dirty": False}},
               "stages": [{"stage": "login", "site": "A", "state": "ok", "seconds": 7}, {"stage": "console", "site": "B", "state": "fail", "seconds": 130}],
               "verify": [{"site": "A", "kind": "deploy", "name": "ns/web", "state": "ok", "detail": "1/1"},
                          {"site": "A", "kind": "deploy", "name": "ns/old", "state": "stopped", "detail": "replicas=0"},
                          {"site": "A", "kind": "route", "name": "ns/web", "state": "ok", "detail": "HTTP-200", "host": "web.example.test"},
                          {"site": "A", "kind": "route", "name": "ns/bad", "state": "ng", "detail": "HTTP-503", "host": "bad.example.test"}]}
        (base / "runs" / "20261224-110000.json").write_text(json.dumps(old))
        (base / "runs" / "20261224-120000.json").write_text(json.dumps(new))
        (base / "logs" / "20261224-120000-console-B.log").write_text("start\n\x1b[31mERR\x1b[0m token sha256~abcDEF123 failed\nlast line\n")

    def test_result(self):
        self.seed_result()
        status, r = self.call("/api/runs/20261224-120000-111/result")
        self.assertEqual((status, r["available"], r["result"]), (200, True, "fail"))
        self.assertEqual(r["columns"], ["login", "console"])
        self.assertEqual(r["failure"]["stage"], "console")
        self.assertIn("last line", r["failure"]["tail"])
        self.assertNotIn("abcDEF123", r["failure"]["tail"])  # ログの末尾も、伏せる
        self.assertNotIn("\x1b", r["failure"]["tail"])
        self.assertEqual(r["links"], [{"site": "A", "name": "web", "url": "https://web.example.test/"}])  # 応答がある Route だけ
        self.assertEqual((r["verify"]["A"]["deploy_ok"], r["verify"]["A"]["deploy_total"], r["verify"]["A"]["stopped"]), (1, 1, ["ns/old"]))
        self.assertIn("aaa1111", r["compare"]); self.assertIn("bbb2222", r["compare"])
        self.assertEqual(self.call("/api/runs/20261224-130000-222/result")[1], {"available": False})
        self.assertEqual(self.call("/api/runs/20261224-1300/result")[0], 400)

    SAMPLE = """#!/usr/bin/env bash
# ====
#   ./droneshop.sh up         [opts]      構築
#   ./droneshop.sh sync       [opts]      同期する
#   ./droneshop.sh wipe-all   [opts]      全部消す
#   ./droneshop.sh init                   対話で登録
#   ./droneshop.sh ghost                  分岐の無いコマンド
#
# 共通オプション:
#   --site A,B     対象サイトを絞る
#   -n, --dry-run  実行せず表示
# ====
set -uo pipefail
PLAN_UP="login:ALL build:A,B deploy:ALL"
: "${NEW_FLAG:=on}"   # 新しい設定です
: "${API_TOKEN:=x}"
CMD="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --site)    S="$2"; shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
    esac
done
case "$CMD" in
    up)    echo up ;;
    sync)  echo sync ;;
    wipe-all) echo wipe ;;
    init)  echo init ;;
esac
"""

    def with_script(self, text):
        old = server.SCRIPT
        p = W / "analyzed.sh"
        p.write_text(text)
        server.SCRIPT = p
        self.addCleanup(lambda: setattr(server, "SCRIPT", old))
        for f in (server.manifest_file(), server.allow_file()):
            f.unlink(missing_ok=True)

    def test_analysis_and_allow(self):
        self.with_script(self.SAMPLE)
        v = self.call("/api/analysis")[1]
        cmds = {c["name"]: c for c in v["current"]["commands"]}
        self.assertEqual((cmds["sync"]["risk"], cmds["wipe-all"]["risk"], cmds["up"]["risk"]), ("change", "danger", "change"))
        self.assertFalse(cmds["init"]["runnable"])    # 対話が要るものは、実行できない
        self.assertFalse(cmds["ghost"]["runnable"])   # 分岐が無いものは、実行できない
        self.assertEqual(v["current"]["stages"], ["login", "build", "deploy"])
        self.assertEqual([o["flag"] for o in v["current"]["options"]], ["--site", "--dry-run"])
        names = [x["name"] for x in v["current"]["vars"]]
        self.assertIn("NEW_FLAG", names); self.assertNotIn("API_TOKEN", names)  # 秘密らしい名前は、除く
        self.assertTrue(v["diff"]["first"])
        # 許可していないコマンドは、実行できない
        self.assertEqual(self.call("/api/runs", {"command": "sync"})[0], 400)
        # 許可の指定: 実行できないものと、不正な引数は、拒否する
        self.assertEqual(self.call("/api/analysis/adopt", {"allow": {"init": {"enabled": True}}})[0], 400)
        self.assertEqual(self.call("/api/analysis/adopt", {"allow": {"ghost": {"enabled": True}}})[0], 400)
        self.assertEqual(self.call("/api/analysis/adopt", {"allow": {"sync": {"enabled": True, "args": "a;rm -rf"}}})[0], 400)
        status, r = self.call("/api/analysis/adopt", {"allow": {"sync": {"enabled": True, "args": ""}, "wipe-all": {"enabled": True}}})
        self.assertEqual((status, r["enabled"]), (200, ["sync", "wipe-all"]))
        self.assertIn("sync", self.call("/api/meta")[1]["commands"])
        self.assertEqual(server.build_args({"command": "sync"}), ["sync", "--dry-run"])             # 既定は dry-run
        self.assertEqual(server.build_args({"command": "sync", "dryRun": False, "sites": ["A"]}), ["sync", "--site", "A"])
        with self.assertRaises(ValueError):                                                          # 破壊的なものは、確認の印が要る
            server.build_args({"command": "wipe-all", "dryRun": False})
        self.assertEqual(server.build_args({"command": "wipe-all", "dryRun": False, "confirmDanger": True}), ["wipe-all", "--yes"])
        # droneshop.sh が変わると、許可は自動で無効になり、差が出る
        self.with_script(self.SAMPLE.replace("    sync)  echo sync ;;\n", "").replace("login:ALL ", ""))
        server.manifest_file().write_text(json.dumps(server.analyze.analyze(W / "analyzed.sh")))
        with self.assertRaises(ValueError):
            server.build_args({"command": "sync"})

    def test_template_stale_and_analysis_template(self):
        self.with_script(self.SAMPLE)
        status, t = self.call("/api/analysis/template", {"name": "標準構成"})
        self.assertEqual(status, 201)
        self.assertEqual(t["baseline"]["stages"], ["login", "build", "deploy"])
        got = next(x for x in self.call("/api/meta")[1]["templates"] if x["id"] == t["id"])
        self.assertEqual(got["problems"], [])
        self.with_script(self.SAMPLE.replace("build:A,B ", "build:A,B package:ALL "))
        got = next(x for x in self.call("/api/meta")[1]["templates"] if x["id"] == t["id"])
        self.assertTrue(any("増えたステージ: package" in p for p in got["problems"]))
        self.with_script(self.SAMPLE.replace("login:ALL ", ""))
        old = {"id": "x", "command": "up", "stages": ["login"]}
        self.assertTrue(any("ステージ login が" in p for p in server.template_problems(old)))
        self.call(f"/api/templates/{t['id']}/delete", {})

    def test_analysis_upload(self):
        st, r = self.call("/api/analysis/upload", {"name": "other.sh", "text": self.SAMPLE})
        self.assertEqual(st, 200)
        self.assertTrue(r["uploaded"])
        self.assertEqual(r["current"]["script"], "other.sh")
        self.assertEqual(r["current"]["stages"], ["login", "build", "deploy"])
        self.assertIn("sync", [c["name"] for c in r["current"]["commands"]])
        self.assertEqual(self.call("/api/runs", {"command": "sync"})[0], 400)  # 解析しただけでは、実行できない
        self.assertFalse(server.allow_file().exists() and "sync" in server.allow_file().read_text())
        self.assertEqual(self.call("/api/analysis/upload", {"name": "x.txt", "text": "hello"})[0], 400)       # シェルではない
        self.assertEqual(self.call("/api/analysis/upload", {"name": "x.sh", "text": "a\x00b"})[0], 400)       # バイナリ
        self.assertEqual(self.call("/api/analysis/upload", {"name": "x.sh", "text": "#!/bin/sh\n" + "x" * 600000})[0], 400)
        self.assertEqual(self.call("/api/analysis/upload", {"name": "", "text": "#!"})[0], 400)

    def test_kubeconfig_host_path_fallback(self):
        # clusters.env のパスが、ホストの絶対パス (コンテナの中に無い) でも、.droneshop/ の同名のファイルを使う
        saved = server.CONFIG.read_text()
        alt = server.STATE.parent / "kubeconfig-A"
        try:
            server.CONFIG.write_text("SITE_A_KUBECONFIG=/nonexistent/host/.droneshop/kubeconfig-A\n")
            alt.write_text("x")
            self.assertEqual(server.site_kubeconfig("A"), alt)
            server.CONFIG.write_text("SITE_A_KUBECONFIG=/nonexistent/other-name\n")
            self.assertEqual(str(server.site_kubeconfig("A")), "/nonexistent/other-name")
        finally:
            server.CONFIG.write_text(saved)
            alt.unlink(missing_ok=True)

    def test_delete_and_prune(self):
        ids = []
        for _ in range(3):
            ids.append(self.call("/api/runs", {"command": "status"})[1]["id"])
            self.wait()
            time.sleep(0.01)
        status, body = self.call(f"/api/runs/{ids[0]}/delete", {})
        self.assertEqual((status, body["deleted"]), (200, 2))  # 記録 (.json) とログ (.log)
        self.assertFalse(any(r["id"] == ids[0] for r in self.call("/api/runs")[1]["runs"]))
        self.assertEqual(self.call(f"/api/runs/{ids[0]}/log")[1]["text"], "")
        self.assertEqual(self.call("/api/runs/..%2f..%2fetc/delete", {})[0], 404)  # 不正な id は消さない
        self.assertEqual(self.call("/api/runs/prune", {"keep": "x"})[0], 400)
        self.assertEqual(self.call("/api/runs/prune", {"keep": -1})[0], 400)
        status, body = self.call("/api/runs/prune", {"keep": 1})
        self.assertEqual(status, 200)
        self.assertEqual(len(self.call("/api/runs")[1]["runs"]), 1)
        self.assertEqual(self.call(f"/api/runs/{ids[0]}/delete", {}, headers={})[0], 403)  # 画面からの要求だけ

    def test_one_at_a_time_and_stop(self):
        self.assertEqual(self.call("/api/runs", {"command": "status", "sites": ["DH"]})[0], 201)
        self.assertEqual(self.call("/api/runs", {"command": "status"})[0], 409)
        self.assertEqual(self.call("/api/stop", {})[1], {"stopped": True})
        self.assertEqual(self.wait()["status"], "stopped")

    def test_rejects_other_sites(self):
        self.assertEqual(self.call("/api/runs", {"command": "status"}, headers={})[0], 403)
        self.assertEqual(self.call("/api/runs", {"command": "status"},
                                   headers={"X-Droneshop-UI": "1", "Origin": "http://evil.example"})[0], 403)
        self.assertEqual(self.call("/api/runs", headers={"Host": "evil.example"})[0], 403)
        self.assertEqual(self.call("/api/runs/..%2Fx/log")[0], 404)


class MaskTest(unittest.TestCase):
    def test_keeps_color_unless_masked(self):
        self.assertEqual(server.mask("\x1b[33mwarn\x1b[0m\x1b[2K"), "\x1b[33mwarn\x1b[0m")
        self.assertEqual(server.mask("\x1b[33mDomain Token: sha256~\x1b[0mabc123"), "Domain Token: ********")


class GithubTokenTest(unittest.TestCase):
    def test_saved_but_never_returned(self):
        import tempfile
        from unittest import mock
        from pathlib import Path
        fake = "ghp_" + "a" * 36
        with tempfile.TemporaryDirectory() as d, mock.patch.object(server, "CONFIG", Path(d) / "clusters.env"):
            self.assertFalse(server.github_state()["hasToken"])
            for bad in ("", "abc", fake + "\nX=1", None):
                with self.assertRaises(ValueError):
                    server.save_github({"token": bad})
            self.assertEqual(server.save_github({"token": fake}), {"saved": True})
            self.assertEqual(server.github_state(), {"hasToken": True})
            self.assertNotIn("GITHUB_TOKEN", server.read_config())
            self.assertEqual((Path(d) / "clusters.env").stat().st_mode & 0o777, 0o600)


class KeycloakPasswordTest(unittest.TestCase):
    def test_saved_but_never_returned(self):
        import tempfile
        from unittest import mock
        from pathlib import Path
        with tempfile.TemporaryDirectory() as d, mock.patch.object(server, "STATE", Path(d) / "webui"):
            self.assertEqual(server.keycloak_state(), {"initial": False, "users": False})
            for bad in ({}, {"initial": "short"}, {"initial": "abcdefgh\nX=1"}, {"users": 'abcdefg"h'}, {"users": "abc defgh"}, {"initial": 5}):
                with self.assertRaises(ValueError):
                    server.save_keycloak(bad)
            self.assertEqual(server.save_keycloak({"initial": "Aaaa-1111-xx"}), {"saved": ["initial"]})
            self.assertEqual(server.save_keycloak({"users": "Bbbb-2222-yy"}), {"saved": ["users"]})
            self.assertEqual(server.keycloak_state(), {"initial": True, "users": True})
            f = Path(d) / "secrets.env"
            self.assertEqual(f.stat().st_mode & 0o777, 0o600)
            self.assertIn("KEYCLOAK_INITIAL_USER_PASSWORD=Aaaa-1111-xx", f.read_text())
            server.save_keycloak({"initial": "Cccc-3333-zz"})  # 置き換え。もう一方は残る
            txt = f.read_text()
            self.assertEqual(txt.count("KEYCLOAK_INITIAL_USER_PASSWORD="), 1)
            self.assertIn("KEYCLOAK_USER_PASSWORD=Bbbb-2222-yy", txt)
            self.assertNotIn("Aaaa", json.dumps(server.keycloak_state()))


if __name__ == "__main__":
    unittest.main()
