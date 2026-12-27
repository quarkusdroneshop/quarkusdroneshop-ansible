"""openmetadata-register-factory-glossary.py の紐付け。偽の API で確かめる"""
import importlib.util
import unittest
from pathlib import Path

PATH = Path(__file__).resolve().parents[1] / "script" / "openmetadata-register-factory-glossary.py"
_spec = importlib.util.spec_from_file_location("glossary", PATH)
glossary = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(glossary)


class Api:
    def __init__(self):
        self.tags = {}
        self.approved = set()
        self.suspended = False
        self.workflow = []
        self.fail_approval = False

    def __call__(self, method, path, body=None, params=None, missing_ok=False):
        if path == "services/messagingServices":
            return {"data": [{"name": glossary.products.SITE_SERVICE}]}
        if method == "PUT" and "workflowDefinitions" in path:
            self.suspended = path.endswith("/suspend")
            self.workflow.append(path.split("/")[-1])
            return {}
        if method == "PATCH" and path.startswith("glossaryTerms/"):
            if not self.suspended or self.fail_approval:
                raise SystemExit("HTTP 403")
            self.approved.add(path.split("/", 1)[1])
            return {}
        if path.startswith("glossaryTerms/name/"):
            key = "glossaryTerms/" + path.split("/name/")[1]
            return {"id": key.split("/", 1)[1], "relatedTerms": [],
                    "entityStatus": "Approved" if key.split("/", 1)[1] in self.approved else "Draft"}
        if method == "PATCH":
            name = body[0]["value"]
            for tag in name if isinstance(name, list) else [name]:
                short = tag["tagFQN"].split(".")[-1]
                assert any(a.endswith(short) for a in self.approved), f"承認の前に紐付けている: {short}"
            if path.startswith("topics/"):
                raise SystemExit("HTTP 400")
            value = body[0]["value"]
            self.tags.setdefault(path, []).extend(value if isinstance(value, list) else [value])
            return {}
        if path.startswith(("topics/", "dataProducts/")):
            key = path.replace("/name/", "/")
            return {"id": key.split("/", 1)[1], "tags": list(self.tags.get(key, []))}
        return {"id": path, "relatedTerms": []}


class LinksTest(unittest.TestCase):
    def test_every_product_gets_concept_and_field_terms(self):
        links = glossary.links()
        for _name, (_d, product, _t) in glossary.CONCEPTS.items():
            self.assertGreater(sum(1 for _n, p, k in links if p == product and k == "dataProduct"), 1, product)
        self.assertIn(("partId", "parts-stock", "dataProduct"), links)

    def test_topic_failure_does_not_stop_data_products(self):
        api = Api()
        with self.assertRaises(SystemExit):
            glossary.register(api, True)
        expected = {(n, p) for n, p, k in glossary.links() if k == "dataProduct"}
        got = {(t["tagFQN"].split(".")[-1], path.split("/")[-1])
               for path, tags in api.tags.items() for t in tags}
        self.assertEqual(expected, got)

    def test_draft_terms_are_approved(self):
        api = Api()
        with self.assertRaises(SystemExit):
            glossary.register(api, True)
        self.assertEqual(set(glossary.terms()), {a.split(".")[-1] for a in api.approved})

    def test_workflow_is_resumed_even_when_approval_fails(self):
        api = Api()
        api.fail_approval = True
        with self.assertRaises(SystemExit):
            glossary.register(api, True)
        self.assertEqual(["suspend", "resume"], api.workflow)
        self.assertFalse(api.suspended)


if __name__ == "__main__":
    unittest.main()
