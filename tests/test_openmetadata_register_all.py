"""openmetadata-register-all.sh を、python と oc の代役で動かし、順番と引数を確かめる。"""
import os
import subprocess
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "script" / "openmetadata-register-all.sh"

FAKE_PYTHON = r'''#!/usr/bin/env bash
if [ "$1" = - ]; then cat >/dev/null; echo fetched-token; exit 0; fi
answer=""; [ -t 0 ] || read -r answer || true
echo "$(basename "$1") ${*:2} answer=$answer host=$OM_HOST token=$OM_TOKEN" >> "$CALLS"
case "$1" in *"${FAIL_ON:-none}"*) exit 1 ;; esac
'''


def run(tmp_path, *args, **env):
    (tmp_path / "python").write_text(FAKE_PYTHON)
    (tmp_path / "python").chmod(0o755)
    (tmp_path / "oc").write_text("#!/bin/sh\necho om.example.com\n")
    (tmp_path / "oc").chmod(0o755)
    (tmp_path / "curl").write_text(
        '#!/bin/sh\ncase "$*" in *apps/trigger*) cat >/dev/null; echo "reindex $*" >> "$CALLS.reindex"; '
        'printf %s "${REINDEX_CODE:-200}"; exit 0 ;; esac\nexit ${CURL_EXIT:-0}\n')
    (tmp_path / "curl").chmod(0o755)
    (tmp_path / "dp" / "metadata").mkdir(parents=True, exist_ok=True)
    calls = tmp_path / "calls"
    calls.write_text("")
    result = subprocess.run(
        ["bash", str(SCRIPT), *args], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
        env={"PATH": f"{tmp_path}:{os.environ['PATH']}", "PYTHON": str(tmp_path / "python"),
             "CALLS": str(calls), "DATAPRODUCTS_DIR": str(tmp_path / "dp"), **env})
    return result, calls.read_text().splitlines()


NAMES = ["register-factory-products", "register-git-products", "register-factory-glossary",
         "register-git-glossary", "import-contracts"]


def test_plan_only_without_apply(tmp_path):
    result, calls = run(tmp_path, ASSUME_YES="1")
    assert result.returncode == 0, result.stderr
    assert [c.split()[0] for c in calls] == [f"openmetadata-{n}.py" for n in NAMES]
    assert not [c for c in calls if "--apply" in c or "answer=yes" in c]


def test_apply_answers_yes_and_fetches_a_token_without_printing_it(tmp_path):
    result, calls = run(tmp_path, "--apply", ASSUME_YES="1")
    assert result.returncode == 0, result.stderr
    assert all("--apply answer=yes host=https://om.example.com token=fetched-token" in c for c in calls)
    assert "fetched-token" not in result.stdout + result.stderr


def test_continues_after_a_failure_and_reports_it(tmp_path):
    result, calls = run(tmp_path, "--apply", ASSUME_YES="1", FAIL_ON="git-products", OM_TOKEN="given")
    assert result.returncode == 1
    assert len(calls) == len(NAMES)
    assert "register-git-products" in result.stderr


def test_stops_when_openmetadata_does_not_answer(tmp_path):
    result, calls = run(tmp_path, "--apply", CURL_EXIT="1", OM_WAIT_TRIES="2", OM_WAIT_SECONDS="0")
    assert result.returncode == 1
    assert not calls


def test_rebuilds_the_search_index_after_apply(tmp_path):
    result, _ = run(tmp_path, "--apply", ASSUME_YES="1")
    assert result.returncode == 0, result.stderr
    assert "apps/trigger/SearchIndexingApplication" in (tmp_path / "calls.reindex").read_text()
    assert "fetched-token" not in (tmp_path / "calls.reindex").read_text()


def test_does_not_rebuild_the_index_without_apply(tmp_path):
    run(tmp_path, ASSUME_YES="1")
    assert not (tmp_path / "calls.reindex").exists()


def test_a_failed_rebuild_does_not_fail_the_registration(tmp_path):
    result, _ = run(tmp_path, "--apply", ASSUME_YES="1", REINDEX_CODE="403")
    assert result.returncode == 0
    assert "Search Indexing" in result.stderr
