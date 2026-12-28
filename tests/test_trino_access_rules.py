import json
from pathlib import Path

RULES = json.loads((Path(__file__).resolve().parent.parent
                    / "openshift/dataproducts/trino-access-control-rules.json").read_text())


def test_customer_columns_are_masked_before_the_catch_all():
    tables = RULES["tables"]
    for name in ("customer_events_history", "profile_full"):
        index = next(i for i, rule in enumerate(tables) if rule.get("table") == name)
        assert index < len(tables) - 1
        masked = {c["name"] for c in tables[index]["columns"] if c.get("mask")}
        assert masked == {"customer_name", "loyalty_member_id"}
    assert tables[-1] == {"privileges": tables[-1]["privileges"]}


def test_only_openmetadata_can_be_impersonated():
    assert [rule["new_user"] for rule in RULES["impersonation"]] == ["openmetadata"]
