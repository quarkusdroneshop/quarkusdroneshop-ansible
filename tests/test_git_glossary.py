"""openmetadata-register-git-glossary.py を、偽の API で確かめる"""
import importlib.util
import unittest
from pathlib import Path

PATH = Path(__file__).resolve().parents[1] / "script" / "openmetadata-register-git-glossary.py"
_spec = importlib.util.spec_from_file_location("git_glossary", PATH)
mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(mod)


class GitGlossaryTest(unittest.TestCase):
    def test_links_both_products_on_their_own_sites(self):
        g, tags = mod.load(), {}

        def call(method, path, body=None, params=None, missing_ok=False):
            if path == "services/messagingServices":
                return {"data": [{"name": "x-kafka-asite:1"}, {"name": "x-kafka-bsite:1"}]}
            if method == "PATCH":
                value = body[0]["value"]
                tags.setdefault(path, []).extend(value if isinstance(value, list) else [value])
                return {}
            if path.startswith(("topics/", "dataProducts/")):
                key = path.replace("/name/", "/")
                return {"id": key.split("/", 1)[1], "tags": list(tags.get(key, []))}
            return {"id": path, "relatedTerms": [], "entityStatus": "Approved"}

        g.register(call, True)
        short = {k: {t["tagFQN"].split(".")[-1] for t in v} for k, v in tags.items()}
        self.assertIn("lineItemId", short["dataProducts/delivery-performance"])
        self.assertIn("deliveryStatus", short["dataProducts/order-tracking"])
        self.assertIn("topics/x-kafka-asite%3A1.dataproduct-order-tracking", short)
        self.assertIn("topics/x-kafka-bsite%3A1.dataproduct-delivery-performance", short)


if __name__ == "__main__":
    unittest.main()
