#!/usr/bin/env python3
"""Unit checks for files/loki_gate.py: the token checks, the tenant choice, and
a live gate between a fake Grafana (its signing keys) and a fake Loki that
records what reaches it.

The real Grafana and Loki are covered by `just prove-observability`.

Run: python3 tests/test_loki_gate.py
"""

import base64
import http.server
import importlib.util
import json
import os
import socket
import sys
import tempfile
import threading
import time
import traceback
import urllib.error
import urllib.request

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("lg", os.path.join(HERE, "..", "files", "loki_gate.py"))
lg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lg)

TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def b64(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


class Signer:
    """A Grafana signing key: makes identity tokens and publishes its JWKS."""

    def __init__(self, kid="id-test-es256"):
        self.kid = kid
        self.key = ec.generate_private_key(ec.SECP256R1())

    def jwk(self):
        n = self.key.public_key().public_numbers()
        return {"kty": "EC", "crv": "P-256", "kid": self.kid, "use": "sig", "alg": "ES256",
                "x": b64(n.x.to_bytes(32, "big")), "y": b64(n.y.to_bytes(32, "big"))}

    def token(self, **over):
        now = int(time.time())
        claims = {"aud": "org:1", "exp": now + 600, "iat": now, "iss": "https://grafana.test/", "role": "Viewer",
                  "sub": "user:7", "type": "user", "username": "alice", "authenticatedBy": "jwt"}
        claims.update(over)
        head = {"alg": "ES256", "kid": self.kid, "typ": "jwt"}
        h, p = b64(json.dumps(head).encode()), b64(json.dumps(claims).encode())
        r, s = decode_dss_signature(self.key.sign(f"{h}.{p}".encode(), ec.ECDSA(hashes.SHA256())))
        return f"{h}.{p}.{b64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}"


class Keys:
    def __init__(self, *signers):
        self.by_kid = {s.kid: s.key.public_key() for s in signers}

    def get(self, kid):
        return self.by_kid.get(kid)


def denied(fn, *a, **k):
    try:
        fn(*a, **k)
    except lg.Denied as e:
        return str(e)
    raise AssertionError("not denied")


def tenants_dir(*names):
    d = tempfile.mkdtemp()
    for n in names:
        open(os.path.join(d, n), "w").close()
    return d


@test
def a_valid_token_names_its_user():
    s = Signer()
    claims = lg.verify_identity(s.token(), Keys(s), 1)
    assert claims["username"] == "alice" and claims["role"] == "Viewer"


@test
def tokens_that_are_refused():
    s, other = Signer(), Signer("other-key")
    keys = Keys(s)
    assert "no identity token" in denied(lg.verify_identity, None, keys, 1)
    assert "no identity token" in denied(lg.verify_identity, "", keys, 1)
    assert "malformed" in denied(lg.verify_identity, "a.b", keys, 1)
    assert "unknown key" in denied(lg.verify_identity, other.token(), keys, 1)
    # Signed by another key under the trusted key's id.
    forged = Signer(s.kid)
    assert "does not verify" in denied(lg.verify_identity, forged.token(), keys, 1)
    # A token whose claims were changed after signing.
    h, p, sig = s.token().split(".")
    claims = json.loads(base64.urlsafe_b64decode(p + "=="))
    claims["role"] = "Admin"
    assert "does not verify" in denied(lg.verify_identity, f"{h}.{b64(json.dumps(claims).encode())}.{sig}", keys, 1)
    assert "expired" in denied(lg.verify_identity, s.token(exp=int(time.time()) - 120), keys, 1)
    assert "org:1" in denied(lg.verify_identity, s.token(aud="org:2"), keys, 1)
    assert "not name a user" in denied(lg.verify_identity, s.token(type="service-account", sub="service-account:2"), keys, 1)
    assert "not name a user" in denied(lg.verify_identity, s.token(sub="api-key:3"), keys, 1)
    assert "organization role" in denied(lg.verify_identity, s.token(role="None"), keys, 1)
    # alg "none" and HS256 in the header.
    for alg in ("none", "HS256"):
        h = b64(json.dumps({"alg": alg, "kid": s.kid}).encode())
        _, p, sig = s.token().split(".")
        assert "not ES256" in denied(lg.verify_identity, f"{h}.{p}.{sig}", keys, 1)
    # Within the clock skew, an expired token still passes.
    lg.verify_identity(s.token(exp=int(time.time()) - 10), keys, 1)


@test
def admins_read_every_tenant_others_their_own():
    d = tenants_dir("slurm-bob", "slurm-alice", "slurm-_unattributed", "fake", ".hidden", "bad|name")
    assert lg.tenants_for({"role": "Admin", "username": "root"}, d) == "fake|slurm-_unattributed|slurm-alice|slurm-bob"
    assert lg.tenants_for({"role": "Viewer", "username": "alice"}, d) == "slurm-alice"
    assert lg.tenants_for({"role": "Editor", "username": "carol"}, d) == "slurm-carol", "a user with no jobs yet gets their own, empty tenant"
    assert lg.tenants_for({"role": "Admin", "username": "x"}, tenants_dir()) == lg.NO_TENANT
    assert lg.tenants_for({"role": "Admin", "username": "x"}, "/nonexistent/dir") == lg.NO_TENANT
    for login in ("_unattributed", "a|b", "", "../etc", "x" * 101, "with space"):
        assert "not a Slurm user name" in denied(lg.tenants_for, {"role": "Viewer", "username": login}, d), login


@test
def only_loki_read_paths_pass():
    for path in ("/loki/api/v1/query_range", "/loki/api/v1/query", "/loki/api/v1/labels",
                 "/loki/api/v1/label/node/values", "/loki/api/v1/series", "/loki/api/v1/index/volume",
                 "/loki/api/v1/index/volume_range", "/loki/api/v1/index/stats", "/loki/api/v1/detected_fields",
                 "/loki/api/v1/detected_field/slurm_user/values", "/loki/api/v1/detected_labels",
                 "/loki/api/v1/patterns", "/loki/api/v1/status/buildinfo"):
        assert lg.read_allowed("GET", path), path
    assert lg.read_allowed("POST", "/loki/api/v1/query_range")
    for path in ("/loki/api/v1/push", "/loki/api/v1/tail", "/loki/api/v1/delete", "/loki/api/v1/rules",
                 "/api/prom/push", "/loki/api/v1/label/a/b/values", "/ready", "/config", "/loki/api/v1/labels/x",
                 "/loki/api/v1/query_range/../push"):
        assert not lg.read_allowed("GET", path), path
    assert not lg.read_allowed("DELETE", "/loki/api/v1/labels")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def serve(handler):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", free_port()), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


@test
def the_gate_sets_the_tenant_and_drops_the_rest():
    signer = Signer()
    seen = []

    class Grafana(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps({"keys": [signer.jwk()]}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    class Loki(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            seen.append((self.path, {k.lower(): v for k, v in self.headers.items()}))
            body = b'{"status":"success","data":[]}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        do_POST = do_GET

        def log_message(self, *a):
            pass

    _, grafana = serve(Grafana)
    _, loki = serve(Loki)
    tdir = tenants_dir("slurm-alice", "slurm-bob")

    class Cfg:
        pass

    cfg = Cfg()
    cfg.loki, cfg.tenants, cfg.org, cfg.timeout = loki, tdir, 1, 10
    keys = lg.GrafanaKeys(grafana + "/api/signing-keys/keys", min_refresh=0)
    _, gate = serve(lg.make_handler(cfg, keys))

    def call(path, headers=None, method="GET"):
        req = urllib.request.Request(gate + path, headers=headers or {}, method=method)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return r.status
        except urllib.error.HTTPError as e:
            return e.code

    path = "/loki/api/v1/labels?start=1"
    sneaky = {"X-Scope-OrgID": "bob", "Authorization": "Bearer x", "X-Grafana-User": "bob", "Cookie": "a=b"}
    assert call(path, {"X-Grafana-Id": signer.token(), **sneaky}) == 200
    assert seen[-1][0] == path
    got = seen[-1][1]
    assert got["x-scope-orgid"] == "slurm-alice", got
    assert not {"authorization", "x-grafana-user", "cookie", "x-grafana-id"} & set(got), got
    assert call(path, {"X-Grafana-Id": signer.token(role="Admin", username="admin")}) == 200
    assert seen[-1][1]["x-scope-orgid"] == "slurm-alice|slurm-bob"
    n = len(seen)
    assert call(path) == 403, "no token"
    assert call(path, {"X-Grafana-Id": Signer(signer.kid).token()}) == 403, "forged"
    assert call("/loki/api/v1/push", {"X-Grafana-Id": signer.token(role="Admin")}, "POST") == 403
    assert call("/loki/api/v1/tail?query=x", {"X-Grafana-Id": signer.token(role="Admin")}) == 403
    assert call(path, {"X-Grafana-Id": signer.token()}, "DELETE") == 403
    assert len(seen) == n, "nothing refused reached Loki"
    assert call("/-/ready") == 200
    # A key Grafana rotated in is fetched when a token names it.
    rotated = Signer("id-rotated")
    old = signer.key
    signer.key, signer.kid = rotated.key, rotated.kid
    assert call(path, {"X-Grafana-Id": signer.token(username="bob")}) == 200
    assert seen[-1][1]["x-scope-orgid"] == "slurm-bob"
    del old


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
