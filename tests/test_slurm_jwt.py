#!/usr/bin/env python3
"""Unit checks for scripts/slurm_jwt.py, on temporary files with a fake systemd.

Covers what one VM cannot show: machines that share a configuration directory,
a site that trusts another issuer, a failure half way, symlinks, includes.
Real Slurm is covered by `just prove-slurm-jwt`.

Run: python3 tests/test_slurm_jwt.py
"""

import importlib.util
import json
import os
import shutil
import sys
import tempfile
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("sj", os.path.join(HERE, "..", "scripts", "slurm_jwt.py"))
sj = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sj)

# Not root here: owners stay as they are.
os.chown = lambda *a, **k: None
sj.SETTLE = 0

REALM = [
    {"kid": "k1", "kty": "RSA", "alg": "RS256", "use": "sig", "n": "AQAB", "e": "AQAB"},
    {"kid": "enc", "kty": "RSA", "alg": "RSA-OAEP", "use": "enc", "n": "AQAB", "e": "AQAB"},
]
realm = {"keys": list(REALM)}
sj.fetch_realm_keys = lambda url: list(realm["keys"])


class Systemd:
    """Units: active or not, when they started, and whether they come back up."""

    def __init__(self):
        self.units = {}
        self.restarts = []
        self.broken = set()

    def start(self, unit):
        self.units[unit] = {"active": True, "start": time.time()}

    def run(self, cmd, **kw):
        class R:
            returncode = 0
            stdout = ""
        r = R()
        unit = cmd[-1]
        if cmd[1] == "is-active":
            r.returncode = 0 if self.units.get(unit, {}).get("active") else 3
        elif cmd[1] == "show":
            u = self.units.get(unit)
            r.stdout = str(int((u["start"] - (time.time() - time.monotonic())) * 1e6)) if u else "0"
        elif cmd[1] == "restart":
            self.restarts.append(unit)
            time.sleep(0.01)
            self.units[unit] = {"active": unit not in self.broken, "start": time.time()}
        return r


def machine(sd):
    """Point the helper at one machine's fake systemd."""
    sj.subprocess.run = sd.run


class Args:
    def __init__(self, state, targets=(), url="https://auth.example/realms/vantage/protocol/openid-connect/certs"):
        self.state, self.targets, self.url = state, list(targets), url


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def read(path):
    with open(path) as f:
        return f.read()


BASE = "ClusterName=prod\nAuthType=auth/munge\nAuthAltTypes=auth/jwt\nAuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key\n"
DBD = "AuthType=auth/munge\nAuthAltTypes=auth/jwt\nAuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key\nStorageType=accounting_storage/mysql\n"

TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def setup():
    root = tempfile.mkdtemp()
    etc = os.path.join(root, "etc")
    write(f"{etc}/slurm.conf", BASE)
    write(f"{etc}/slurmdbd.conf", DBD)
    realm["keys"] = list(REALM)
    return root, etc


def tick():
    time.sleep(0.02)


@test
def apply_then_remove_restores_bytes():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); sd.start("slurmdbd.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    assert "jwks=" in read(f"{etc}/slurm.conf") and "userclaimfield=preferred_username" in read(f"{etc}/slurmdbd.conf")
    assert sorted(sd.restarts) == ["slurmctld.service", "slurmdbd.service"], sd.restarts
    assert sd.restarts[0] == "slurmdbd.service", "slurmdbd restarts first"
    sd.restarts.clear(); tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    assert sd.restarts == [], f"a second apply restarts nothing: {sd.restarts}"
    tick()
    sj.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/slurm.conf") == BASE and read(f"{etc}/slurmdbd.conf") == DBD
    assert sorted(os.listdir(etc)) == ["slurm.conf", "slurmdbd.conf"], os.listdir(etc)


@test
def rotation_restarts_both_daemons_sharing_the_file():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); sd.start("slurmdbd.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    sd.restarts.clear(); tick()
    realm["keys"] = REALM + [{"kid": "k2", "kty": "RSA", "alg": "RS256", "n": "AQAB", "e": "AQAB"}]
    sj.cmd_refresh(Args(f"{root}/s"))
    assert sorted(sd.restarts) == ["slurmctld.service", "slurmdbd.service"], sd.restarts
    sd.restarts.clear(); tick()
    sj.cmd_refresh(Args(f"{root}/s"))
    assert sd.restarts == [], "an unchanged realm restarts nothing"


@test
def backup_controller_on_shared_directory():
    root, etc = setup()
    a, b = Systemd(), Systemd()
    a.start("slurmctld.service"); b.start("slurmctld.service")
    tick()
    machine(a); sj.cmd_apply(Args(f"{root}/a", [f"slurmctld={etc}/slurm.conf"]))
    tick()
    machine(b); sj.cmd_apply(Args(f"{root}/b", [f"slurmctld={etc}/slurm.conf"]))
    assert b.restarts == ["slurmctld.service"], f"the backup restarts onto the shared settings: {b.restarts}"
    state_b = json.load(open(f"{root}/b/state.json"))
    assert state_b["targets"]["slurmctld"]["before"]["params"] == "jwt_key=/etc/slurm/jwt_hs256.key", "the backup notes the real original"
    tick()
    # Destroy in the worse order: the backup first, then the primary.
    machine(b); sj.cmd_remove(Args(f"{root}/b"))
    tick()
    machine(a); sj.cmd_remove(Args(f"{root}/a"))
    assert read(f"{etc}/slurm.conf") == BASE, read(f"{etc}/slurm.conf")
    assert sorted(os.listdir(etc)) == ["slurm.conf", "slurmdbd.conf"], os.listdir(etc)
    assert a.restarts.count("slurmctld.service") >= 2 and b.restarts.count("slurmctld.service") >= 2


@test
def peer_restored_first_still_restarts_here():
    root, etc = setup()
    a, b = Systemd(), Systemd()
    a.start("slurmctld.service"); b.start("slurmctld.service")
    tick()
    machine(a); sj.cmd_apply(Args(f"{root}/a", [f"slurmctld={etc}/slurm.conf"]))
    tick()
    machine(b); sj.cmd_apply(Args(f"{root}/b", [f"slurmctld={etc}/slurm.conf"]))
    tick()
    machine(a); sj.cmd_remove(Args(f"{root}/a"))
    # b's hourly refresh must not bring the key file back.
    tick()
    machine(b); b.restarts.clear(); sj.cmd_refresh(Args(f"{root}/b"))
    assert not os.path.exists(f"{etc}/jwks.json"), "a refresh after a peer's removal brought the key file back"
    tick()
    sj.cmd_remove(Args(f"{root}/b"))
    assert "slurmctld.service" in b.restarts, "the backup restarts off the old settings"
    assert read(f"{etc}/slurm.conf") == BASE
    assert sorted(os.listdir(etc)) == ["slurm.conf", "slurmdbd.conf"], os.listdir(etc)


@test
def site_issuer_is_merged_not_overwritten():
    root, etc = setup()
    site = {"keys": [{"kid": "site-1", "kty": "RSA", "alg": "RS256", "n": "AQAB", "e": "AQAB"}]}
    write(f"{etc}/site-idp.json", json.dumps(site))
    write(f"{etc}/slurm.conf", BASE.replace("jwt_hs256.key\n", f"jwt_hs256.key,jwks={etc}/site-idp.json,userclaimfield=preferred_username\n"))
    before = read(f"{etc}/slurm.conf")
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    assert json.loads(read(f"{etc}/site-idp.json")) == site, "the site's file is untouched"
    merged = json.loads(read(f"{etc}/vantage-jwks.json"))
    assert {k["kid"] for k in merged["keys"]} == {"k1", "enc", "site-1"}, merged
    assert f"jwks={etc}/vantage-jwks.json" in read(f"{etc}/slurm.conf")
    # The site adds a key: the next refresh carries it.
    site["keys"].append({"kid": "site-2", "kty": "RSA", "alg": "RS256", "n": "AQAB", "e": "AQAB"})
    write(f"{etc}/site-idp.json", json.dumps(site))
    tick(); sj.cmd_refresh(Args(f"{root}/s"))
    assert "site-2" in read(f"{etc}/vantage-jwks.json")
    tick(); sj.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/slurm.conf") == before
    assert not os.path.exists(f"{etc}/vantage-jwks.json")


@test
def other_userclaimfield_is_refused():
    root, etc = setup()
    write(f"{etc}/slurm.conf", BASE.replace("jwt_hs256.key\n", "jwt_hs256.key,userclaimfield=sub\n"))
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    try:
        sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    except sj.Fail as e:
        assert "userclaimfield=sub" in str(e)
    else:
        raise AssertionError("apply took over userclaimfield=sub")
    assert "jwks" not in read(f"{etc}/slurm.conf") and sd.restarts == []


@test
def failure_half_way_is_undone_and_caught_up():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); sd.start("slurmdbd.service"); machine(sd)
    tick()
    real_set = sj.set_value
    calls = {"n": 0}

    def flaky(conf, *a, **k):
        if conf.endswith("slurmdbd.conf"):
            raise OSError("disk full")
        calls["n"] += 1
        return real_set(conf, *a, **k)
    sj.set_value = flaky
    try:
        sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    except OSError:
        pass
    finally:
        sj.set_value = real_set
    assert read(f"{etc}/slurm.conf") == BASE, "slurm.conf is put back after the failure"
    assert not os.path.exists(f"{etc}/jwks.json"), "the key file is taken back"
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    assert sorted(sd.restarts) == ["slurmctld.service", "slurmdbd.service"], sd.restarts


@test
def daemon_that_will_not_start_is_rolled_back():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); sd.start("slurmdbd.service"); machine(sd)
    sd.broken.add("slurmctld.service")
    tick()
    try:
        sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf", f"slurmdbd={etc}/slurmdbd.conf"]))
    except sj.Fail as e:
        assert "did not stay running" in str(e)
    else:
        raise AssertionError("a daemon that did not come back was not reported")
    assert read(f"{etc}/slurm.conf") == BASE and read(f"{etc}/slurmdbd.conf") == DBD
    assert not os.path.exists(f"{etc}/jwks.json")


@test
def symlinked_conf_stays_a_symlink():
    root, etc = setup()
    shared = os.path.join(root, "nfs")
    os.makedirs(shared)
    shutil.move(f"{etc}/slurm.conf", f"{shared}/slurm.conf")
    os.symlink(f"{shared}/slurm.conf", f"{etc}/slurm.conf")
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    assert os.path.islink(f"{etc}/slurm.conf") and "jwks=" in read(f"{shared}/slurm.conf")
    tick(); sj.cmd_remove(Args(f"{root}/s"))
    assert os.path.islink(f"{etc}/slurm.conf") and read(f"{shared}/slurm.conf") == BASE


@test
def include_with_cluster_name_is_followed():
    root, etc = setup()
    write(f"{etc}/slurm.conf", "ClusterName=Prod\nAuthType=auth/munge\nInclude auth-%c.conf\n")
    write(f"{etc}/auth-prod.conf", "AuthAltTypes=auth/jwt\nAuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key\n")
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    assert "jwt_key=/etc/slurm/jwt_hs256.key,jwks=" in read(f"{etc}/auth-prod.conf"), "the include's line is the one edited"
    assert "AuthAltParameters" not in read(f"{etc}/slurm.conf")


@test
def missing_include_and_continuation_are_refused():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    write(f"{etc}/slurm.conf", BASE + "Include nowhere.conf\n")
    try:
        sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
        raise AssertionError("a missing include was not reported")
    except sj.Fail as e:
        assert "does not exist" in str(e)
    write(f"{etc}/slurm.conf", "AuthAltTypes=auth/jwt\nAuthAltParameters=jwt_key=/k,\\\ndisable_token_creation\n")
    try:
        sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
        raise AssertionError("a continued line was not reported")
    except sj.Fail as e:
        assert "continues" in str(e)


@test
def forget_keeps_slurm_as_it_is():
    root, etc = setup()
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    configured = read(f"{etc}/slurm.conf")
    sj.cmd_forget(Args(f"{root}/s"))
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    realm["keys"] = REALM + [{"kid": "k3", "kty": "RSA", "alg": "RS256", "n": "AQAB", "e": "AQAB"}]
    tick(); sj.cmd_refresh(Args(f"{root}/s"))
    keys_now = read(f"{etc}/jwks.json")
    tick(); sj.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/slurm.conf") == configured, "settings stay as they were at forget"
    assert read(f"{etc}/jwks.json") == keys_now, "the key file Slurm names keeps its current keys"


@test
def charm_written_realm_file_is_taken_over():
    # A Juju cluster whose slurmctld already trusts the realm (vantage-oidc).
    root, etc = setup()
    # The charm's layout: the same keys, in Keycloak's order, not indented.
    write(f"{etc}/jwks.json", json.dumps({"keys": list(reversed(REALM))}))
    write(f"{etc}/slurm.conf", BASE.replace("jwt_hs256.key\n", f"jwt_hs256.key,jwks={etc}/jwks.json,userclaimfield=preferred_username\n"))
    before = read(f"{etc}/slurm.conf")
    sd = Systemd(); sd.start("slurmctld.service"); machine(sd)
    tick()
    sj.cmd_apply(Args(f"{root}/s", [f"slurmctld={etc}/slurm.conf"]))
    assert read(f"{etc}/slurm.conf") == before and not os.path.exists(f"{etc}/vantage-jwks.json")
    assert sd.restarts == [], f"the same keys in the charm's layout restart nothing: {sd.restarts}"
    tick(); sj.cmd_remove(Args(f"{root}/s"))
    assert read(f"{etc}/slurm.conf") == before and os.path.exists(f"{etc}/jwks.json"), "a file Slurm still names stays"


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
