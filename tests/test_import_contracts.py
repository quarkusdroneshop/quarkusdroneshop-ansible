"""openmetadata-import-contracts.py を、偽の API で確かめる"""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

PATH = Path(__file__).resolve().parents[1] / "script" / "openmetadata-import-contracts.py"
_spec = importlib.util.spec_from_file_location("imp", PATH)
imp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(imp)

GIT = {"description": "git の説明", "sla": {"timezone": "x"}, "termsOfUse": {"content": "規約", "inherited": False}}


class ImportTest(unittest.TestCase):
    def test_only_empty_fields_are_written(self):
        ops = imp.plan(GIT, {"description": "画面の説明", "sla": {}, "termsOfUse": None})
        self.assertEqual(["/sla", "/termsOfUse"], [o["path"] for o in ops])
        self.assertEqual({"content": "規約"}, ops[1]["value"])

    def test_force_replaces_differences(self):
        ops = imp.plan(GIT, {"description": "画面の説明", "sla": {"timezone": "x"}, "termsOfUse": {"content": "規約"}}, force=True)
        self.assertEqual([("replace", "/description")], [(o["op"], o["path"]) for o in ops])

    def test_one_failure_does_not_stop_and_dry_run_writes_nothing(self):
        written = []

        def call(method, path, body=None, params=None, missing_ok=False):
            if method == "PATCH":
                if path.endswith("/a"):
                    raise SystemExit("HTTP 403")
                written.append(path)
                return {}
            if path == "dataContracts/entity":
                return {"id": params["entityId"]}
            name = path.split("/")[-1]
            return None if name == "gone" else {"id": name}

        with tempfile.TemporaryDirectory() as d:
            Path(d, "contracts").mkdir()
            for n in ("a", "b", "gone"):
                Path(d, "contracts", n + ".json").write_text(json.dumps(GIT), encoding="utf-8")
            self.assertEqual(2, imp.restore(call, str, d, apply=False))
            self.assertEqual([], written)
            with self.assertRaises(SystemExit):
                imp.restore(call, str, d, apply=True)
            self.assertEqual(["dataContracts/b"], written)


if __name__ == "__main__":
    unittest.main()
