#!/usr/bin/env python3
"""Slurm settings the monitoring needs, on a machine that runs slurmctld.

Run as root by scripts/slurm_settings.sh (apply) and scripts/uninstall.sh
(remove, forget). Each setting is one key, set in the file Slurm reads it from
(includes followed), with what was there before noted so remove puts it back:

  slurm.conf (slurmctld hands it to configless slurmd and sackd):
    MetricsType=metrics/openmetrics              Prometheus reads slurmctld's metrics
    RelayIOPlugin=relay_io/uds_json              job output to the node's collector
    RelayIODefaultEnabled=yes
    RelayIOParameters=socket=<path>
    AcctGatherProfileType=acct_gather_profile/influxdb   job profiling
  acct_gather.conf, next to slurm.conf (configless ships it too):
    ProfileInfluxDB*                             where the profiles go

A key the site already sets to something else is left alone and the apply
fails, naming it: the module does not take over a choice the site made.

The notes are kept next to the files, in .vantage-agents-slurm-settings.json
under a lock, so backup controllers that share the directory agree on them.
slurmctld restarts when its settings changed after it started, then
scontrol reconfigure hands the new files to the nodes.

Usage:
    slurm_settings.py apply  --state DIR --conf SLURM_CONF --settings FILE
    slurm_settings.py remove --state DIR
    slurm_settings.py forget --state DIR
"""

import argparse
import contextlib
import fcntl
import json
import os
import pwd
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

from slurm_jwt import (  # noqa: E402  (after the path)
    PAIR, Fail, Run, effective, load_json, read, restart_all, say, set_value, started_at,
    is_active, write_atomic,
)

SIDECAR = ".vantage-agents-slurm-settings.json"
SIDECAR_LOCK = ".vantage-agents-slurm-settings.lock"
ACCT = "acct_gather.conf"
UNIT = "slurmctld"


class Notes:
    """What each file said before the module, per key, shared by the machines of one directory."""

    def __init__(self, directory):
        self.dir = directory
        self.path = os.path.join(directory, SIDECAR)

    def __enter__(self):
        self.fd = os.open(os.path.join(self.dir, SIDECAR_LOCK), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.lockf(self.fd, fcntl.LOCK_EX)
        self.data = load_json(self.path, {"files": {}, "set": {}, "created": [], "changed_at": 0})
        return self

    def save(self):
        write_atomic(self.path, json.dumps(self.data, indent=2, sort_keys=True) + "\n", 0o600, 0, 0)

    def stamp(self):
        self.data["changed_at"] = time.time()
        self.save()

    def drop(self):
        for name in (SIDECAR, SIDECAR_LOCK):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(os.path.join(self.dir, name))

    def __exit__(self, *exc):
        with contextlib.suppress(OSError):
            fcntl.lockf(self.fd, fcntl.LOCK_UN)
        os.close(self.fd)


def acct_value(path, key):
    """The value of key in acct_gather.conf (the last one), or None. No includes there."""
    if not os.path.exists(path):
        return None
    pat = re.compile(PAIR % key.lower())
    found = None
    for line in read(path).split("\n"):
        body = line.split("#", 1)[0]
        for m in pat.finditer(body):
            found = m.group(3).strip('"')
    return found


def acct_set(path, key, value, run, owner):
    """Set key=value in acct_gather.conf (None removes it). True if the file changed."""
    if acct_value(path, key) == value:
        return False
    run.keep(path)
    lines = read(path).split("\n") if os.path.exists(path) else []
    pat = re.compile(PAIR % key.lower())
    out = [ln for ln in lines if not pat.search(ln.split("#", 1)[0])]
    while out and out[-1] == "":
        out.pop()
    if value is not None:
        out.append(f"{key}={value}")
    text = "\n".join(out) + "\n" if out else ""
    uid, gid = owner
    write_atomic(path, text, 0o600, uid, gid)
    return True


def current(conf, acct, key, where):
    if where == "acct":
        return acct_value(acct, key)
    hit = effective(conf, key.lower())
    return hit[2] if hit else None


def put(conf, acct, key, where, value, run, owner):
    if where == "acct":
        return acct_set(acct, key, value, run, owner)
    return set_value(conf, key.lower(), key, value, run)


def restart_if_behind(notes, run):
    unit = f"{UNIT}.service"
    if not is_active(unit):
        say(f"{unit} is not running here; it picks the settings up when it starts")
        return False
    start = started_at(unit)
    if start is not None and notes.data.get("changed_at", 0) > start:
        restart_all({unit}, run)
        return True
    return False


def restore_acct_stat(notes, acct, run, only_if_clear=True):
    """The mode and owner acct_gather.conf had before the module, once none of its keys is left."""
    old = notes.data.get("acct_stat")
    if not old or not os.path.exists(acct):
        return
    if only_if_clear and any(name.startswith("acct:") for name in notes.data["set"]):
        return
    st = os.stat(acct)
    if [st.st_mode & 0o7777, st.st_uid, st.st_gid] != old:
        run.keep(acct)
        os.chmod(acct, old[0])
        os.chown(acct, old[1], old[2])
        say("put back the mode and owner of acct_gather.conf")
    del notes.data["acct_stat"]
    notes.save()


def slurm_owner(conf, fallback):
    """slurmctld reads acct_gather.conf as SlurmUser: the file is that user's, 0600."""
    hit = effective(conf, "slurmuser")
    name = hit[2] if hit else "root"
    try:
        pw = pwd.getpwnam(name)
    except KeyError:
        return fallback
    return (pw.pw_uid, pw.pw_gid)


def cmd_apply(args):
    with open(args.settings, encoding="utf-8") as f:
        want = json.load(f)  # [{"key": K, "where": "conf"|"acct", "value": V}]
    conf = os.path.realpath(args.conf)
    if not os.path.isfile(conf):
        raise Fail(f"no slurm.conf at {args.conf}")
    acct = os.path.join(os.path.dirname(conf), ACCT)
    st = os.stat(conf)
    owner = slurm_owner(conf, (st.st_uid, st.st_gid))
    # Before anything else: remove and forget find the notes from it, even
    # after an apply that refused or failed.
    os.makedirs(args.state, mode=0o700, exist_ok=True)
    write_atomic(os.path.join(args.state, "settings-state.json"),
                 json.dumps({"conf": conf, "acct": acct}) + "\n", 0o600, 0, 0)
    run = Run()
    with Notes(os.path.dirname(conf)) as notes:
        try:
            # Every refusal before any change.
            for s in want:
                k, where, v = s["key"], s["where"], s["value"]
                have = current(conf, acct, k, where)
                ours = notes.data["set"].get(f"{where}:{k}")
                if have is not None and have != v and have != ours:
                    raise Fail(
                        f"{k} is already set to {have} ({'acct_gather.conf' if where == 'acct' else 'slurm.conf'}), "
                        f"and the module needs {v}. It does not take over a setting the site chose: change it "
                        "yourself, or turn off the feature that needs it."
                    )
            if not os.path.exists(acct) and any(s["where"] == "acct" for s in want):
                if acct not in notes.data["created"]:
                    notes.data["created"].append(acct)
            elif (os.path.exists(acct) and acct not in notes.data["created"]
                  and "acct_stat" not in notes.data and any(s["where"] == "acct" for s in want)):
                # The site's file becomes SlurmUser's, 0600, while it holds the
                # module's password: as it was, once the keys go.
                ast = os.stat(acct)
                notes.data["acct_stat"] = [ast.st_mode & 0o7777, ast.st_uid, ast.st_gid]
            for s in want:
                k, where, v = s["key"], s["where"], s["value"]
                name = f"{where}:{k}"
                if name not in notes.data["files"]:
                    notes.data["files"][name] = current(conf, acct, k, where)
            notes.save()
            # acct_gather.conf before slurm.conf: the profile plugin reads it at startup.
            for s in sorted(want, key=lambda s: 0 if s["where"] == "acct" else 1):
                k, where, v = s["key"], s["where"], s["value"]
                if put(conf, acct, k, where, v, run, owner):
                    say(f"set {k}={'*****' if 'pass' in k.lower() else v}")
                    notes.data["set"][f"{where}:{k}"] = v
                    notes.stamp()
                elif notes.data["set"].get(f"{where}:{k}") != v:
                    notes.data["set"][f"{where}:{k}"] = v
                    notes.save()
            # Keys a previous apply set that this one no longer wants (a feature turned off).
            wanted = {f"{s['where']}:{s['key']}" for s in want}
            for name in sorted(set(notes.data["set"]) - wanted):
                where, _, k = name.partition(":")
                if current(conf, acct, k, where) == notes.data["set"][name]:
                    if put(conf, acct, k, where, notes.data["files"].get(name), run, owner):
                        say(f"put back {k}")
                        notes.stamp()
                del notes.data["set"][name]
                notes.data["files"].pop(name, None)
                notes.save()
            restore_acct_stat(notes, acct, run)
        except BaseException:
            run.undo()
            raise
        restarted = restart_if_behind(notes, run)
    say("Slurm settings in place" + ("" if restarted else "; nothing needed a restart"))


def cmd_remove(args):
    state = load_json(os.path.join(args.state, "settings-state.json"), None)
    if not state or not os.path.isfile(state["conf"]):
        say("no Slurm settings of the module's to take back here")
        return
    conf, acct = state["conf"], state["acct"]
    st = os.stat(conf)
    owner = slurm_owner(conf, (st.st_uid, st.st_gid))
    run = Run()
    with Notes(os.path.dirname(conf)) as notes:
        try:
            for name, ours in sorted(notes.data["set"].items()):
                where, _, k = name.partition(":")
                # Someone changed it since: theirs now.
                if current(conf, acct, k, where) != ours:
                    continue
                if put(conf, acct, k, where, notes.data["files"].get(name), run, owner):
                    say(f"put back {k}")
                    notes.stamp()
            for path in notes.data["created"]:
                if os.path.exists(path) and not read(path).strip():
                    run.keep(path)
                    os.unlink(path)
            restore_acct_stat(notes, acct, run, only_if_clear=False)
        except BaseException:
            run.undo()
            raise
        restart_if_behind(notes, run)
        notes.drop()
    os.unlink(os.path.join(args.state, "settings-state.json"))
    say("Slurm is back to its own settings")


def cmd_forget(args):
    state = load_json(os.path.join(args.state, "settings-state.json"), None)
    if not state or not os.path.isfile(state["conf"]):
        return
    with Notes(os.path.dirname(state["conf"])) as notes:
        notes.drop()
    os.unlink(os.path.join(args.state, "settings-state.json"))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("command", choices=["apply", "remove", "forget"])
    p.add_argument("--state", required=True)
    p.add_argument("--conf")
    p.add_argument("--settings")
    args = p.parse_args()
    if os.geteuid() != 0:
        raise Fail("this must run as root")
    if args.command == "apply" and not (args.conf and args.settings):
        raise Fail("apply needs --conf and --settings")
    {"apply": cmd_apply, "remove": cmd_remove, "forget": cmd_forget}[args.command](args)


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"vantage-agents: {e}", file=sys.stderr)
        sys.exit(1)
