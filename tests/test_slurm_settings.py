#!/usr/bin/env python3
"""Unit checks for scripts/slurm_settings.py, on temporary files with a fake systemd.

Run: python3 tests/test_slurm_settings.py
"""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "scripts"))
spec = importlib.util.spec_from_file_location("ss", os.path.join(HERE, "..", "scripts", "slurm_settings.py"))
ss = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ss)
sj = sys.modules["slurm_jwt"]

# Not root here: owners stay as they are.
os.chown = lambda *a, **k: None
sj.SETTLE = 0
sj.shutil.which = lambda *a, **k: None  # no scontrol: reconfigure only says so


class Systemd:
    def __init__(self):
        self.units, self.restarts = {}, []

    def start(self, unit):
        self.units[unit] = {"active": True, "start": time.time()}

    def run(self, cmd, **kw):
        class R:
            returncode = 0
            stdout = ""
            stderr = ""
        r = R()
        unit = cmd[-1]
        if cmd[:2] == ["systemctl", "is-active"]:
            r.returncode = 0 if self.units.get(unit, {}).get("active") else 3
        elif cmd[:2] == ["systemctl", "show"]:
            u = self.units.get(unit)
            if "ActiveEnterTimestampMonotonic" in cmd:
                r.stdout = str(int((u["start"] - (time.time() - time.monotonic())) * 1e6)) if u else "0"
        elif cmd[:2] == ["systemctl", "restart"]:
            self.restarts.append(unit)
            time.sleep(0.01)
            self.start(unit)
        return r


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def read(path):
    with open(path) as f:
        return f.read()


BASE = "ClusterName=prod\nSlurmUser=root\nAuthType=auth/munge\n"
LOGS = [
    {"key": "RelayIOPlugin", "where": "conf", "value": "relay_io/uds_json"},
    {"key": "RelayIODefaultEnabled", "where": "conf", "value": "yes"},
    {"key": "RelayIOParameters", "where": "conf", "value": "socket=/run/vantage-relay-io/relay-io.sock"},
]
METRICS = [{"key": "MetricsType", "where": "conf", "value": "metrics/openmetrics"}]
PROFILE = [
    {"key": "AcctGatherProfileType", "where": "conf", "value": "acct_gather_profile/influxdb"},
    {"key": "ProfileInfluxDBHost", "where": "acct", "value": "10.0.0.9:8086"},
    {"key": "ProfileInfluxDBPass", "where": "acct", "value": "s3cret"},
]

TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


class Args:
    def __init__(self, state, conf=None, settings=None):
        self.state, self.conf, self.settings = state, conf, settings


def setup(base=BASE):
    root = tempfile.mkdtemp()
    etc = os.path.join(root, "etc")
    write(f"{etc}/slurm.conf", base)
    sd = Systemd()
    sd.start("slurmctld.service")
    subprocess.run = sd.run
    time.sleep(0.02)
    return root, etc, sd


def apply(root, etc, settings):
    path = os.path.join(root, f"settings-{time.monotonic_ns()}.json")
    write(path, json.dumps(settings))
    ss.cmd_apply(Args(f"{root}/s", f"{etc}/slurm.conf", path))


@test
def apply_then_remove_restores_bytes():
    root, etc, sd = setup()
    apply(root, etc, METRICS + LOGS + PROFILE)
    conf = read(f"{etc}/slurm.conf")
    assert "MetricsType=metrics/openmetrics" in conf and "RelayIOParameters=socket=/run/vantage-relay-io/relay-io.sock" in conf
    acct = read(f"{etc}/acct_gather.conf")
    assert "ProfileInfluxDBHost=10.0.0.9:8086" in acct and oct(os.stat(f"{etc}/acct_gather.conf").st_mode & 0o777) == "0o600"
    assert sd.restarts == ["slurmctld.service"], sd.restarts
    sd.restarts.clear(); time.sleep(0.02)
    apply(root, etc, METRICS + LOGS + PROFILE)
    assert sd.restarts == [], f"a second apply restarts nothing: {sd.restarts}"
    time.sleep(0.02)
    ss.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/slurm.conf") == BASE, read(f"{etc}/slurm.conf")
    assert sorted(os.listdir(etc)) == ["slurm.conf"], os.listdir(etc)
    assert sd.restarts == ["slurmctld.service"], sd.restarts


@test
def a_site_choice_is_refused_and_nothing_changes():
    base = BASE + "MetricsType=metrics/none\n"
    root, etc, sd = setup(base)
    try:
        apply(root, etc, METRICS + LOGS)
    except sj.Fail as e:
        assert "MetricsType is already set to metrics/none" in str(e), e
    else:
        raise AssertionError("apply took over the site's MetricsType")
    assert read(f"{etc}/slurm.conf") == base and sd.restarts == []


@test
def a_feature_turned_off_puts_its_keys_back():
    root, etc, sd = setup(BASE + "RelayIODefaultEnabled=no\n")
    try:
        apply(root, etc, METRICS + LOGS)
    except sj.Fail:
        pass
    else:
        raise AssertionError("RelayIODefaultEnabled=no is the site's")
    root, etc, sd = setup()
    apply(root, etc, METRICS + LOGS)
    time.sleep(0.02); sd.restarts.clear()
    apply(root, etc, METRICS)
    conf = read(f"{etc}/slurm.conf")
    assert "RelayIO" not in conf and "MetricsType=metrics/openmetrics" in conf, conf
    assert sd.restarts == ["slurmctld.service"], sd.restarts


@test
def a_value_the_site_changed_since_stays():
    root, etc, sd = setup()
    apply(root, etc, METRICS)
    write(f"{etc}/slurm.conf", read(f"{etc}/slurm.conf").replace("metrics/openmetrics", "metrics/other"))
    time.sleep(0.02)
    ss.cmd_remove(Args(f"{root}/s"))
    assert "MetricsType=metrics/other" in read(f"{etc}/slurm.conf")


@test
def forget_drops_the_notes_only():
    root, etc, sd = setup()
    apply(root, etc, METRICS)
    ss.cmd_forget(Args(f"{root}/s"))
    assert "MetricsType=metrics/openmetrics" in read(f"{etc}/slurm.conf")
    assert sorted(os.listdir(etc)) == ["slurm.conf"], os.listdir(etc)


@test
def a_refused_apply_leaves_nothing_after_remove():
    base = BASE + "MetricsType=metrics/none\n"
    root, etc, sd = setup(base)
    try:
        apply(root, etc, METRICS)
    except sj.Fail:
        pass
    else:
        raise AssertionError("apply took over the site's MetricsType")
    ss.cmd_remove(Args(f"{root}/s"))
    assert sorted(os.listdir(etc)) == ["slurm.conf"], os.listdir(etc)
    assert read(f"{etc}/slurm.conf") == base


@test
def a_site_acct_gather_conf_gets_its_mode_back():
    root, etc, sd = setup()
    site = "EnergyIPMIFrequency=30\n"
    write(f"{etc}/acct_gather.conf", site)
    os.chmod(f"{etc}/acct_gather.conf", 0o644)
    mode = lambda: oct(os.stat(f"{etc}/acct_gather.conf").st_mode & 0o777)
    apply(root, etc, METRICS + PROFILE)
    assert mode() == "0o600", mode()
    time.sleep(0.02)
    # Profiling turned off: the keys go, and the mode comes back.
    apply(root, etc, METRICS)
    assert read(f"{etc}/acct_gather.conf") == site and mode() == "0o644", (read(f"{etc}/acct_gather.conf"), mode())
    apply(root, etc, METRICS + PROFILE)
    assert mode() == "0o600", mode()
    time.sleep(0.02)
    ss.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/acct_gather.conf") == site and mode() == "0o644", mode()


failed = 0
for t in TESTS:
    try:
        t()
        print(f"ok   {t.__name__}")
    except Exception:
        failed += 1
        print(f"FAIL {t.__name__}")
        traceback.print_exc()
print(f"{len(TESTS) - failed} passed, {failed} failed")
sys.exit(1 if failed else 0)
