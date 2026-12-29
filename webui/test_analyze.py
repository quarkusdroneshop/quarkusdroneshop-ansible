"""本物の droneshop.sh と clusters.env.example を解析して、画面が頼っている項目が、読めることを確かめる。
droneshop.sh の書き方を、約束事から外すと、ここで気づける。"""
import unittest
from pathlib import Path

import analyze

ROOT = Path(__file__).resolve().parent.parent


class RealScriptTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.m = analyze.analyze(ROOT / "droneshop.sh", ROOT / "clusters.env.example")

    def test_commands(self):
        names = {c["name"]: c for c in self.m["commands"]}
        for need in ("up", "down", "status", "verify", "overview", "preflight", "history", "redeploy", "doctor"):
            self.assertIn(need, names)
            self.assertTrue(names[need]["inDispatch"], need)
        self.assertEqual(names["down"]["risk"], "danger")
        self.assertEqual(names["status"]["risk"], "safe")
        self.assertFalse(names["init"]["runnable"])  # 対話が要る

    def test_auto_values_are_hidden(self):
        names = {v["name"] for v in analyze.parse_vars("", "#ASITE_APICURIO_REGISTRY_URL=\n#BSITE_APICURIO_REGISTRY_URL=\n#DISK_SIZE_GB=200\n")}
        self.assertEqual(names, {"DISK_SIZE_GB"})

    def test_options_stages_vars(self):
        flags = {o["flag"]: o for o in self.m["options"]}
        for need in ("--site", "--only", "--from", "--dry-run", "--yes"):
            self.assertIn(need, flags)
        self.assertTrue(flags["--site"]["takesValue"])
        self.assertFalse(flags["--dry-run"]["takesValue"])
        self.assertEqual(self.m["stages"][0], "login")
        self.assertIn("gitops", self.m["stages"])
        self.assertEqual(set(self.m["plans"]), {"up", "down", "stop", "start"})
        names = {v["name"] for v in self.m["vars"]}
        self.assertTrue({"DISK_SIZE_GB", "ENABLE_GPU", "APPS_A"} <= names)
        self.assertFalse(any("TOKEN" in n or "PASSWORD" in n or "KEY" in n for n in names))


class DiffTest(unittest.TestCase):
    def test_diff(self):
        a = {"scriptSha256": "1", "commands": [{"name": "up"}], "options": [{"flag": "--site"}], "vars": [{"name": "A"}], "stages": ["x", "y"]}
        b = {"scriptSha256": "2", "commands": [{"name": "up"}, {"name": "sync"}], "options": [], "vars": [{"name": "A"}, {"name": "B"}], "stages": ["y", "x", "z"]}
        d = analyze.diff(a, b)
        self.assertEqual((d["commands"]["added"], d["options"]["removed"], d["vars"]["added"], d["stages"]["added"]), (["sync"], ["--site"], ["B"], ["z"]))
        self.assertTrue(d["stages"]["reordered"] and d["changed"])
        self.assertTrue(analyze.diff(None, b)["first"])


if __name__ == "__main__":
    unittest.main()
