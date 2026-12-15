#!/usr/bin/env python3
"""Make slurmctld and slurmdbd accept Vantage user tokens (RS256, from Keycloak).

Run as root by scripts/slurm_jwt.sh (apply), by the hourly refresh timer
(refresh) and by scripts/uninstall.sh (remove, forget).

What Slurm needs, in slurm.conf for slurmctld and in slurmdbd.conf for slurmdbd:

    AuthAltTypes=auth/jwt
    AuthAltParameters=<what was there>,jwks=<file>,userclaimfield=preferred_username

and the realm's keys in <file>. Only slurmctld and slurmdbd load them: slurmrestd
passes the user's token on, and slurmd and sackd never read AuthAltParameters.
Both read the file only at startup, so a change means a restart.

Notes. What a configuration file said before the module is kept next to it, in
.vantage-agents-slurm-jwt.json in the same directory, under a lock: machines
that share the directory (backup controllers on NFS) then agree on it, and the
first to remove puts it back for all. This machine keeps its own notes (which
daemons, which files, a copy of the shared ones) in STATE/state.json.

A daemon is restarted when its key file or its settings changed after it
started, whoever changed them: so a run that failed half way, or another
machine's run on a shared directory, is caught up by the next one.

Usage:
    slurm_jwt.py apply   --state DIR --url URL UNIT=CONF [UNIT=CONF ...]
    slurm_jwt.py refresh --state DIR
    slurm_jwt.py remove  --state DIR
    slurm_jwt.py forget  --state DIR
"""

import argparse
import contextlib
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

USERCLAIMFIELD = "preferred_username"
JWT_TYPE = "auth/jwt"
TYPES = ("authalttypes", "AuthAltTypes")
PARAMS = ("authaltparameters", "AuthAltParameters")
SIDECAR = ".vantage-agents-slurm-jwt.json"
SIDECAR_LOCK = ".vantage-agents-slurm-jwt.lock"
# The module's own key file, when the site's jwks= file holds another issuer's
# keys: the realm's and the site's together.
MERGED = "vantage-jwks.json"
FETCH_TRIES = 5
FETCH_TIMEOUT = 30
SETTLE = 5


def say(msg):
    print(f"vantage-agents: {msg}", flush=True)


class Fail(Exception):
    pass


# ---- Files -------------------------------------------------------------------------


def read(path):
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        return f.read()


def write_atomic(path, text, mode=None, uid=None, gid=None):
    """Replace a file in one step, through a symlink, keeping its owner and mode."""
    real = os.path.realpath(path)
    if os.path.exists(real):
        st = os.stat(real)
        mode = st.st_mode & 0o7777 if mode is None else mode
        uid = st.st_uid if uid is None else uid
        gid = st.st_gid if gid is None else gid
    fd, tmp = tempfile.mkstemp(prefix=".vantage-agents.", dir=os.path.dirname(real))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write(text)
        os.chmod(tmp, 0o644 if mode is None else mode)
        os.chown(tmp, 0 if uid is None else uid, 0 if gid is None else gid)
        os.replace(tmp, real)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


class Run:
    """The files one run changes, so a failure can put every one of them back."""

    def __init__(self):
        self.saved = {}

    def keep(self, path):
        real = os.path.realpath(path)
        if real in self.saved:
            return
        if os.path.exists(real):
            st = os.stat(real)
            self.saved[real] = (read(real), st.st_mode & 0o7777, st.st_uid, st.st_gid)
        else:
            self.saved[real] = None

    def undo(self):
        errors = []
        for path, old in self.saved.items():
            try:
                if old is None:
                    if os.path.exists(path):
                        os.unlink(path)
                else:
                    text, mode, uid, gid = old
                    write_atomic(path, text, mode=mode, uid=uid, gid=gid)
            except OSError as e:
                errors.append(f"{path}: {e}")
        if errors:
            say("could not put back: " + "; ".join(errors))


# ---- The realm's keys -----------------------------------------------------------


def parse_jwks(body, source):
    try:
        doc = json.loads(body)
    except ValueError:
        raise Fail(f"{source} is not JSON, so it is not a key set") from None
    keys = doc.get("keys") if isinstance(doc, dict) else None
    if not isinstance(keys, list) or not keys:
        raise Fail(f"{source} holds no keys")
    for key in keys:
        if not isinstance(key, dict) or not isinstance(key.get("kid"), str) or not key["kid"]:
            raise Fail(f"{source} holds a key without a kid, which Slurm refuses at startup")
    return keys


def fetch_realm_keys(url):
    """The realm's keys, checked so nothing reaches Slurm that it would refuse."""
    last = None
    for attempt in range(1, FETCH_TRIES + 1):
        try:
            req = urllib.request.Request(url, headers={"Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=FETCH_TIMEOUT) as resp:
                body = resp.read()
            break
        except Exception as e:  # noqa: BLE001 - every failure is retried, then reported
            last = e
            if attempt < FETCH_TRIES:
                time.sleep(3)
    else:
        raise Fail(f"could not fetch the realm keys from {url}: {last}")
    keys = parse_jwks(body, url)
    if not any(k.get("kty") == "RSA" and k.get("alg") == "RS256" and k.get("n") and k.get("e") for k in keys):
        raise Fail(f"{url} has no RS256 signing key, so Slurm could not check a Vantage token")
    return keys


def render(keys):
    return json.dumps({"keys": keys}, indent=2, sort_keys=True) + "\n"


def kids(keys):
    return {k["kid"] for k in keys}


def file_keys(path):
    """The keys in a jwks file, or None when it is missing or not a key set."""
    try:
        return parse_jwks(read(path), path)
    except (OSError, Fail):
        return None


def holds(path, text):
    """Whether the file already holds these keys, however it lays them out: the
    Juju charms write the same key set in another layout, and rewriting it
    would only restart the daemons."""
    have = file_keys(path)
    if have is None:
        return False
    canon = lambda keys: sorted(json.dumps(k, sort_keys=True) for k in keys)  # noqa: E731
    return canon(have) == canon(json.loads(text)["keys"])


def content_for(target, realm):
    """What the target's key file must hold: the realm's keys, plus the site's own
    when the file is the module's merged one."""
    keys = list(realm)
    site = target.get("site_jwks")
    if site:
        theirs = file_keys(site)
        if theirs is None:
            raise Fail(f"the site's key file {site}, merged into {target['jwks']}, is missing or unreadable")
        keys += [k for k in theirs if k["kid"] not in kids(realm)]
    return render(keys)


# ---- Slurm's configuration -------------------------------------------------------

# One key=value pair anywhere on a line (Slurm allows several on a line).
PAIR = r'(?i)(^|\s)(%s)\s*=\s*("[^"]*"|[^\s#]+)'
INCLUDE = re.compile(r"(?i)^\s*include\s+(\S+)")


def strip_comment(line):
    out, i = [], 0
    while i < len(line):
        if line[i] == "\\" and i + 1 < len(line) and line[i + 1] == "#":
            out.append("\\#")
            i += 2
            continue
        if line[i] == "#":
            break
        out.append(line[i])
        i += 1
    return "".join(out)


def continues(line):
    body = strip_comment(line).rstrip()
    return (len(body) - len(body.rstrip("\\"))) % 2 == 1


def walk(conf, top=None, seen=None, cluster=None):
    """Yield (file, line index, lines) in the order Slurm reads them, includes inline.

    Like Slurm: a relative Include is taken from the directory of the top file,
    and %c is the cluster name, lowercased. An Include that names a missing
    file is an error, as it is for Slurm.
    """
    top = top or conf
    seen = seen if seen is not None else set()
    cluster = cluster if cluster is not None else [None]
    real = os.path.realpath(conf)
    if real in seen:
        return
    seen.add(real)
    lines = read(conf).split("\n")
    name = re.compile(PAIR % "clustername")
    for i, line in enumerate(lines):
        body = strip_comment(line)
        m = INCLUDE.match(body)
        if m:
            inc = m.group(1)
            if "%c" in inc:
                if not cluster[0]:
                    raise Fail(f"{conf} includes {inc} before it sets ClusterName")
                inc = inc.replace("%c", cluster[0].lower())
            if not os.path.isabs(inc):
                inc = os.path.join(os.path.dirname(top), inc)
            if not os.path.isfile(inc):
                raise Fail(f"{conf} includes {inc}, which does not exist")
            yield from walk(inc, top, seen, cluster)
            continue
        for c in name.finditer(body):
            cluster[0] = c.group(3).strip('"')
        yield conf, i, lines


def effective(conf, key):
    """The setting of key Slurm uses (the last one): (file, line index, value) or None."""
    pat = re.compile(PAIR % key)
    found = None
    for path, i, lines in walk(conf):
        for m in pat.finditer(strip_comment(lines[i])):
            if continues(lines[i]) or (i > 0 and continues(lines[i - 1])):
                raise Fail(f"{path} line {i + 1}: the {key} setting continues over lines with '\\'. Put it on one line, and apply again.")
            found = (path, i, m.group(3).strip('"'))
    return found


def values(conf):
    t, p = effective(conf, TYPES[0]), effective(conf, PARAMS[0])
    return (t[2] if t else None), (p[2] if p else None)


def split_list(value):
    return [p.strip() for p in value.split(",") if p.strip()] if value else []


def param(items, name):
    for item in items:
        k, _, v = item.partition("=")
        if k.strip().lower() == name:
            return v.strip()
    return None


def with_param(items, name, value):
    """Set name=value where it is, or at the end; None takes it out."""
    out, done = [], False
    for item in items:
        if item.partition("=")[0].strip().lower() == name:
            if value is not None and not done:
                out.append(f"{name}={value}")
                done = True
            continue
        out.append(item)
    if value is not None and not done:
        out.append(f"{name}={value}")
    return out


def set_value(conf, key, canonical, value, run):
    """Make the setting Slurm uses equal value (None takes it out). True if a file changed."""
    hit = effective(conf, key)
    if hit is None:
        if value is None:
            return False
        run.keep(conf)
        text = read(conf)
        if text and not text.endswith("\n"):
            text += "\n"
        write_atomic(conf, text + f"{canonical}={value}\n")
        return True
    path, i, current = hit
    if current == value:
        return False
    run.keep(path)
    lines = read(path).split("\n")
    line = lines[i]
    end = len(strip_comment(line))
    body, rest = line[:end], line[end:]
    m = list(re.finditer(PAIR % key, body))[-1]
    if value is None:
        body = (body[: m.start()] + body[m.end():]).rstrip()
        if body.strip():
            lines[i] = body + rest
        elif rest.strip():
            lines[i] = rest.lstrip()
        else:
            del lines[i]
    else:
        lines[i] = body[: m.start(3)] + value + body[m.end(3):] + rest
    write_atomic(path, "\n".join(lines))
    return True


# ---- Notes -------------------------------------------------------------------------


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def load_state(state_dir):
    return load_json(os.path.join(state_dir, "state.json"), {"targets": {}})


def save_state(state_dir, state):
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    write_atomic(os.path.join(state_dir, "state.json"), json.dumps(state, indent=2, sort_keys=True) + "\n", 0o600, 0, 0)


class Shared:
    """The notes kept next to the configuration files of one directory, locked."""

    def __init__(self, directory):
        self.dir = directory
        self.path = os.path.join(directory, SIDECAR)
        self.data = None
        self.fd = None

    def __enter__(self):
        self.fd = os.open(os.path.join(self.dir, SIDECAR_LOCK), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.lockf(self.fd, fcntl.LOCK_EX)
        self.data = load_json(self.path, {"confs": {}, "jwks": {}, "changed_at": 0})
        return self

    def save(self):
        write_atomic(self.path, json.dumps(self.data, indent=2, sort_keys=True) + "\n", 0o600, 0, 0)

    def stamp(self):
        """Settings in this directory changed now: daemons started before must restart."""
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


def conf_dir(conf):
    return os.path.dirname(os.path.realpath(conf))


@contextlib.contextmanager
def shared_for(confs):
    """Lock the notes of every directory involved, always in the same order."""
    with contextlib.ExitStack() as stack:
        out = {}
        for d in sorted({conf_dir(c) for c in confs}):
            out[d] = stack.enter_context(Shared(d))
        yield out


# ---- Daemons ----------------------------------------------------------------------


def is_active(unit):
    return subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0


def started_at(unit):
    """When the unit last became active, in seconds of the wall clock, or None."""
    out = subprocess.run(
        ["systemctl", "show", "-p", "ActiveEnterTimestampMonotonic", "--value", unit],
        capture_output=True, text=True,
    ).stdout.strip()
    if not out.isdigit() or int(out) == 0:
        return None
    return int(out) / 1e6 + (time.time() - time.monotonic())


def behind(state, shared, units=None, conf_mtime=False):
    """The running daemons that started before their key file or settings last changed.

    With conf_mtime, a change to the configuration file counts too: on removal,
    another machine that shares it may have put it back already.
    """
    out = set()
    for unit, t in state["targets"].items():
        if units is not None and unit not in units:
            continue
        service = f"{unit}.service"
        if not is_active(service):
            continue
        start = started_at(service)
        if start is None:
            continue
        sh = shared.get(conf_dir(t["conf"]))
        changed = sh.data.get("changed_at", 0) if sh else 0
        if os.path.exists(t["jwks"]):
            changed = max(changed, os.stat(t["jwks"]).st_mtime)
        if conf_mtime and os.path.exists(t["conf"]):
            changed = max(changed, os.stat(t["conf"]).st_mtime)
        if changed > start:
            out.add(service)
    return out


def reconfigure(unit):
    """Have slurmctld hand its new slurm.conf to configless nodes, as the charms do.

    A restart alone leaves slurmd and sackd on the copy they fetched before,
    and slurmctld warns that their slurm.conf differs. They never read the
    token settings, so this only keeps the cluster's copies in step: a failure
    is reported, not fatal.
    """
    env = dict(os.environ)
    shown = subprocess.run(
        ["systemctl", "show", "-p", "Environment", "--value", unit], capture_output=True, text=True,
    ).stdout.split()
    for pair in shown:
        name, _, value = pair.partition("=")
        if name in ("PATH", "SLURM_CONF", "LD_LIBRARY_PATH"):
            env[name] = value
    path = env.get("PATH", "") + ":/usr/local/bin:/usr/bin:/opt/slurm/bin"
    scontrol = shutil.which("scontrol", path=path)
    if not scontrol:
        say("scontrol not found: run scontrol reconfigure yourself so configless nodes fetch the new slurm.conf")
        return
    try:
        r = subprocess.run([scontrol, "reconfigure"], env=env, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        say("scontrol reconfigure timed out; configless nodes fetch the new slurm.conf at their next reconfigure")
        return
    if r.returncode != 0:
        say(f"scontrol reconfigure failed ({(r.stderr or r.stdout).strip()}); configless nodes keep their copy until the next one")
    else:
        say("configless nodes fetch the new slurm.conf (scontrol reconfigure)")


def restart_all(units, run):
    """Restart each running unit, slurmdbd before slurmctld, and check it stays up.

    One that does not: put back every file this run changed, restart again, fail.
    """
    restarted = []
    for unit in sorted(set(units), key=lambda u: (0 if u.startswith("slurmdbd") else 1, u)):
        if not is_active(unit):
            say(f"{unit} is not running; it picks the change up when it starts")
            continue
        say(f"restarting {unit}")
        subprocess.run(["systemctl", "restart", unit], check=False)
        restarted.append(unit)
        time.sleep(SETTLE)
        if not is_active(unit):
            sys.stderr.write(subprocess.run(
                ["journalctl", "-u", unit, "-n", "20", "--no-pager"], capture_output=True, text=True,
            ).stdout)
            run.undo()
            for u in restarted:
                subprocess.run(["systemctl", "restart", u], check=False)
            raise Fail(
                f"{unit} did not stay running with the new settings. They were taken back, "
                f"and {', '.join(restarted)} restarted as before. Its last log lines are above."
            )
    for unit in restarted:
        if unit.startswith("slurmctld"):
            reconfigure(unit)


# ---- Commands ----------------------------------------------------------------------


def choose_jwks(conf, params, sh, realm):
    """Where the key set goes for one configuration file: (path, site file to merge or None)."""
    d = os.path.dirname(conf)
    ours = {p for p, n in sh.data["jwks"].items() if n.get("created")}
    current = param(split_list(params), "jwks")
    if current and os.path.isabs(current):
        if current in ours or os.path.basename(current) == MERGED:
            return current, sh.data["jwks"].get(current, {}).get("site")
        theirs = file_keys(current)
        if theirs is not None and kids(theirs) - kids(realm):
            # The site trusts another issuer through this file: keep it, and point
            # Slurm at a file that holds both.
            return os.path.join(d, MERGED), current
        return current, None
    default = os.path.join(d, "jwks.json")
    if os.path.exists(default) and default not in ours:
        theirs = file_keys(default)
        if theirs is None or kids(theirs) - kids(realm):
            return os.path.join(d, MERGED), None
    return default, None


def cmd_apply(args):
    targets = {}
    for spec in args.targets:
        unit, _, conf = spec.partition("=")
        if not unit or not os.path.isfile(conf):
            raise Fail(f"no Slurm configuration file {conf} for {unit}")
        targets[unit] = conf
    realm = fetch_realm_keys(args.url)
    state = load_state(args.state)
    state["url"] = args.url
    run = Run()

    with shared_for(targets.values()) as shared:
        try:
            for unit, conf in targets.items():
                sh = shared[conf_dir(conf)]
                key = os.path.realpath(conf)
                types, params = values(conf)
                claim = param(split_list(params), "userclaimfield")
                if claim and claim != USERCLAIMFIELD and key not in sh.data["confs"]:
                    raise Fail(
                        f"{conf} maps tokens to users with userclaimfield={claim}, and Vantage tokens need "
                        f"{USERCLAIMFIELD}. Slurm takes one claim for every issuer, so the module leaves it to you."
                    )
                # What the file said before the module, noted once, for every machine.
                before = sh.data["confs"].setdefault(key, {"types": types, "params": params})
                path, site = choose_jwks(conf, params, sh, realm)
                if path not in sh.data["jwks"]:
                    sh.data["jwks"][path] = {"created": not os.path.exists(path), "site": site}
                sh.save()
                state["targets"][unit] = {
                    "conf": conf, "jwks": path, "site_jwks": site, "before": before,
                    "created": sh.data["jwks"][path]["created"],
                }
            save_state(args.state, state)

            # The key set before the settings: Slurm stops at startup on a jwks= it cannot read.
            for unit in targets:
                t = state["targets"][unit]
                text = content_for(t, realm)
                if not holds(t["jwks"], text):
                    run.keep(t["jwks"])
                    st = os.stat(t["conf"])
                    write_atomic(t["jwks"], text, 0o644, st.st_uid, st.st_gid)

            for unit, conf in targets.items():
                t = state["targets"][unit]
                types, params = values(conf)
                new_types = split_list(types)
                if JWT_TYPE not in new_types:
                    new_types.append(JWT_TYPE)
                items = with_param(split_list(params), "jwks", t["jwks"])
                items = with_param(items, "userclaimfield", USERCLAIMFIELD)
                for (key, canonical), value in ((TYPES, ",".join(new_types)), (PARAMS, ",".join(items))):
                    if set_value(conf, key, canonical, value, run):
                        say(f"set {canonical}={value} for {unit}")
                        shared[conf_dir(conf)].stamp()
        except BaseException:
            run.undo()
            raise

        restart = behind(state, shared, units=set(targets))
        restart_all(restart, run)
    say("Slurm accepts Vantage tokens (" + ", ".join(sorted(targets)) + ")"
        + ("" if restart else "; nothing needed a restart"))


def cmd_refresh(args):
    state = load_state(args.state)
    if not state.get("url") or not state["targets"]:
        raise Fail("nothing to refresh: the module has not configured Slurm here")
    realm = fetch_realm_keys(state["url"])
    run = Run()
    with shared_for([t["conf"] for t in state["targets"].values()]) as shared:
        for t in state["targets"].values():
            # Settings another machine sharing the directory already took back.
            if param(split_list(values(t["conf"])[1]), "jwks") != t["jwks"]:
                continue
            text = content_for(t, realm)
            if holds(t["jwks"], text):
                continue
            run.keep(t["jwks"])
            st = os.stat(t["conf"])
            write_atomic(t["jwks"], text, 0o644, st.st_uid, st.st_gid)
            say(f"the realm's keys changed: {t['jwks']}")
        restart_all(behind(state, shared), run)


def cmd_remove(args):
    state = load_state(args.state)
    run = Run()
    confs = [t["conf"] for t in state["targets"].values() if os.path.isfile(t["conf"])]
    with shared_for(confs) as shared:
        try:
            for unit, t in state["targets"].items():
                conf = t["conf"]
                if not os.path.isfile(conf):
                    continue
                sh = shared[conf_dir(conf)]
                before = sh.data["confs"].get(os.path.realpath(conf), t.get("before") or {})
                was_types, was_items = split_list(before.get("types")), split_list(before.get("params"))
                types, params = values(conf)
                # Take back what the module added; keep what anyone else changed since.
                items = split_list(params)
                for name in ("jwks", "userclaimfield"):
                    items = with_param(items, name, param(was_items, name))
                new_types = split_list(types)
                if JWT_TYPE not in was_types and JWT_TYPE in new_types:
                    new_types.remove(JWT_TYPE)
                for (key, canonical), value, was in (
                    (TYPES, ",".join(new_types) or None, before.get("types")),
                    (PARAMS, ",".join(items) or None, before.get("params")),
                ):
                    if set_value(conf, key, canonical, value if value is not None else was, run):
                        say(f"put back {canonical} for {unit}")
                        sh.stamp()

            # The key files the module made, unless Slurm still names one (it did
            # before the module, or since). Gone before the restart, so nothing
            # (such as the vantage-slurmdbd charm, which adds jwks= while the file
            # exists) can bring the setting back in between.
            still = set()
            for c in confs:
                p = param(split_list(values(c)[1]), "jwks")
                if p:
                    still.add(p)
            made = {t["jwks"] for t in state["targets"].values() if t.get("created")}
            for sh in shared.values():
                made |= {path for path, note in sh.data["jwks"].items() if note.get("created")}
            for path in sorted(made - still):
                if os.path.exists(path):
                    run.keep(path)
                    os.unlink(path)
        except BaseException:
            run.undo()
            raise

        # Every running daemon here restarts if its settings changed since it
        # started, by this machine or another that shares the directory.
        restart_all(behind(state, shared, conf_mtime=True), run)

        for c in confs:
            p = param(split_list(values(c)[1]), "jwks")
            if p and not os.path.exists(p):
                raise Fail(f"{c} names the key file {p}, which is gone: something set it again during the removal")
        for sh in shared.values():
            sh.drop()
    say("Slurm is back to its own token settings")


def cmd_forget(args):
    """uninstall_on_destroy = false: Slurm stays as it is, and a later remove keeps it so."""
    state = load_state(args.state)
    confs = [t["conf"] for t in state["targets"].values() if os.path.isfile(t["conf"])]
    with shared_for(confs) as shared:
        for t in state["targets"].values():
            if t["conf"] not in confs:
                continue
            types, params = values(t["conf"])
            note = {"types": types, "params": params}
            shared[conf_dir(t["conf"])].data["confs"][os.path.realpath(t["conf"])] = note
            t["before"] = note
        for sh in shared.values():
            for note in sh.data["jwks"].values():
                note["created"] = False
            sh.save()
        for t in state["targets"].values():
            t["created"] = False
    save_state(args.state, state)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("command", choices=["apply", "refresh", "remove", "forget"])
    p.add_argument("--state", required=True)
    p.add_argument("--url")
    p.add_argument("targets", nargs="*")
    args = p.parse_args()
    if os.geteuid() != 0:
        raise Fail("this must run as root")
    if args.command == "apply" and (not args.url or not args.targets):
        raise Fail("apply needs --url and at least one UNIT=CONF")
    {"apply": cmd_apply, "refresh": cmd_refresh, "remove": cmd_remove, "forget": cmd_forget}[args.command](args)


if __name__ == "__main__":
    try:
        main()
    except Fail as e:
        print(f"vantage-agents: {e}", file=sys.stderr)
        sys.exit(1)
