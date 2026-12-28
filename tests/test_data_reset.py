"""data-reset.sh を、oc の代役で動かし、順番と、残すものを確かめる。"""
import os
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "openshift" / "data-reset" / "data-reset.sh"

FAKE_OC = r'''#!/usr/bin/env bash
args="$*"
echo "$args" | sed -E 's/--(token|certificate-authority)=[^ ]+ //g' >> "$OC_LOG"
case "$args" in
  *"get applications.argoproj.io -o name"*) echo application.argoproj.io/datamesh-x ;;
  *".status.sync.status"*) echo "${SYNC:-Synced}" ;;
  *".status.operationState.phase"*) echo Succeeded ;;
  *"get pod -l"*) echo pod/p-0 ;;
  *"get pod -o name"*) echo pod/dataproducts-flink-abc-def ;;
  *"get kafkamirrormaker2 -o name"*) echo kafkamirrormaker2/mm ;;
  *"get kafkaconnector -o name"*) : ;;
  *"--list"*) printf '__consumer_offsets\nkafkasql-journal-v3\nregistry-events\nmirrormaker2-cluster-offsets\ndataproduct-equipment-status\norders-in\n' ;;
  *"--describe --topic dataproduct-equipment-status"*) printf 'Topic: t Configs: cleanup.policy=compact\n Partition: 0\n' ;;
  *"--describe"*) printf 'Topic: t Configs: x=y\n Partition: 0\n Partition: 1\n' ;;
  *"jsonpath={.spec.replicas}"*) echo 1 ;;
  *"config?warehouse"*) echo '{"defaults":{"prefix":"p1"}}' ;;
  *"/tables/t1"*) case "$args" in *POST*) : ;; *) echo '{"current-snapshot-id":5}' ;; esac ;;
  *"/namespaces/dataproducts/tables"*) echo '{"identifiers":[{"name":"t1"}]}' ;;
  *"localhost:8081/jobs"*) echo '{"jobs":[{"id":"0123456789abcdef0123456789abcdef","status":"RUNNING"}]}' ;;
  *"to_regclass"*) echo t ;;
esac
cat >/dev/null 2>&1 < /dev/null || true
'''


def run(tmp_path, **env):
    (tmp_path / "oc").write_text(FAKE_OC)
    (tmp_path / "oc").chmod(0o755)
    log = tmp_path / "oc.log"
    log.write_text("")
    sites = {f"K8S_{k}_{s}": "x" for k in ("API_URL", "TOKEN", "CA") for s in "ABC"}
    result = subprocess.run(
        ["bash", str(SCRIPT)],
        env={"PATH": f"{tmp_path}:{os.environ['PATH']}", "OC_LOG": str(log), "POLL_SECONDS": "0", **sites, **env},
        capture_output=True, text=True, timeout=120)
    return result, log.read_text()


CHANGES = (" scale ", " patch ", " annotate ", "TRUNCATE", "delete-records", "--alter", "-X POST", "-X PATCH")


def test_dry_run_changes_nothing(tmp_path):
    result, log = run(tmp_path)
    assert result.returncode == 0, result.stderr
    assert not [c for c in CHANGES if c in log]


def test_full_run_order_and_kept_topics(tmp_path):
    result, log = run(tmp_path, DRY_RUN="false")
    assert result.returncode == 0, result.stderr
    steps = ["--replicas=0", "-X PATCH", "delete-records", "TRUNCATE", "remove-snapshot-ref", "--replicas=1", '"sync":{}']
    positions = [log.index(s) for s in steps]
    assert positions == sorted(positions)
    for kept in ("kafkasql-journal-v3", "__consumer_offsets", "registry-events", "mirrormaker2-cluster-offsets"):
        assert f"--topic {kept}" not in log
    assert "--topic dataproduct-equipment-status --add-config cleanup.policy=delete" in log
    assert "--topic dataproduct-equipment-status --add-config cleanup.policy=compact" in log


def test_stops_before_any_change_when_not_synced(tmp_path):
    result, log = run(tmp_path, DRY_RUN="false", SYNC="OutOfSync")
    assert result.returncode != 0
    assert not [c for c in CHANGES if c in log]


def test_stops_when_target_is_missing(tmp_path):
    result, log = run(tmp_path, DRY_RUN="false", K8S_TOKEN_B="")
    assert result.returncode != 0
    assert not [c for c in CHANGES if c in log]
