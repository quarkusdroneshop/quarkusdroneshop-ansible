"""openmetadata-register-git-products.py を、偽の API で確かめる"""
import importlib.util
import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("git_products", ROOT / "script" / "openmetadata-register-git-products.py")
reg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(reg)
REPO = Path(os.environ.get("DATAPRODUCTS_DIR", ROOT.parent / "datamesh-dataproducts"))


class Api:
    def __init__(self, domains=True):
        self.made, self.domains = {}, domains

    def __call__(self, method, path, body=None, params=None, missing_ok=False):
        if method != "GET":
            key = path if path != "dataContracts" else "contract:" + body["entity"]["id"]
            self.made.setdefault(key, []).append(body)
            return {"id": body.get("name", path), "domains": [{"name": d} for d in body.get("domains", [])]}
        if path == "services/messagingServices":
            return {"data": [{"name": "x-kafka-asite:1"}, {"name": "x-kafka-bsite:1"}]}
        if path.startswith("domains/"):
            return {"id": "d"} if self.domains else None
        if path.endswith("/assets"):
            return {"data": []}
        return None


@unittest.skipUnless((REPO / "metadata" / "contracts").is_dir(), "datamesh-dataproducts がありません")
class RegisterTest(unittest.TestCase):
    def test_creates_topic_product_link_and_contract(self):
        api = Api()
        self.assertEqual(8, reg.register(api, str, reg.collect(REPO), True))
        contract = api.made["contract:order-tracking"][0]
        self.assertIsInstance(contract["termsOfUse"], str)
        self.assertEqual("INTERNAL", contract["security"]["dataClassification"])

    def test_dry_run_and_missing_domain_write_nothing(self):
        api = Api()
        reg.register(api, str, reg.collect(REPO), False)
        self.assertEqual({}, api.made)
        api = Api(domains=False)
        with self.assertRaises(SystemExit):
            reg.register(api, str, reg.collect(REPO), True)
        self.assertEqual({}, api.made)


if __name__ == "__main__":
    unittest.main()
