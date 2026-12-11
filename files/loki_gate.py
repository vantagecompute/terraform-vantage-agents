#!/usr/bin/env python3
"""Let each Grafana user read their own Slurm job logs, and admins all of them.

Grafana OSS cannot limit a data source to some users: every member of an
organization may send any query to any of its data sources. So the check is
made here, between Grafana's Loki data source and Loki, which keeps one Loki
tenant per Slurm user, slurm-<user> (the receiver writes each record to the
tenant of its slurm_user).

On every call to a data source, Grafana sends X-Grafana-Id: a short-lived token
it signs itself (ES256), naming the signed-in user and their role in the
organization. A browser cannot set it: Grafana overwrites or removes it on every
plugin call. This gate checks its signature against Grafana's own keys
(/api/signing-keys/keys), then sets X-Scope-OrgID:
  - an organization Admin (a grafana:admin user) reads every tenant;
  - anyone else reads only slurm-<their login>: the login is their Slurm user
    (both are the Vantage token's preferred_username).
Anything else is refused: a call without a valid token (alerting, anonymous),
and every Loki path but the read API (push, tail, delete, rules...). Only
Accept and Content-Type pass on, so nothing a caller sends picks the tenant.

The tenants are the files in --tenants: the receiver adds one the first time it
sees a user. Standard library and python3-cryptography only.

Usage: loki_gate.py --listen ADDR:PORT --loki URL --grafana URL --tenants DIR [--org N]
"""

import argparse
import base64
import http.client
import http.server
import json
import logging
import os
import re
import sys
import threading
import time
import urllib.parse
import urllib.request

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

log = logging.getLogger("loki-gate")

# A Slurm user's tenant: slurm-<user name> (the receiver's template needs a
# fixed prefix). Loki takes letters, digits and !-_.*'() up to 150 characters;
# this is narrower, and a name starting with "_" is never a user's, so the
# receiver's slurm-_unattributed cannot be claimed.
TENANT_PREFIX = "slurm-"
USER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$")
# What a tenant listing may hold: the receiver's tenants, plus "fake", Loki's
# tenant for logs written before tenants were switched on.
LISTED_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,109}$")
NO_TENANT = "_none"  # an admin before any job: a tenant with nothing in it

# Loki's read API, as Grafana's Loki data source calls it.
READ_PATHS = re.compile(
    r"^/loki/api/v1/("
    r"query|query_range|labels|label/[^/]+/values|series|"
    r"index/stats|index/volume|index/volume_range|"
    r"detected_labels|detected_fields|detected_field/[^/]+/values|"
    r"patterns|format_query|status/buildinfo|drilldown-limits"
    r")$"
)
CLOCK_SKEW = 30  # seconds of grace on the token's expiry


class Denied(Exception):
    """A request the gate refuses; the message goes to the log, not the caller."""


def b64url(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def user_tenant(login):
    """The tenant of a user's own job logs, or None for a login that is not a Slurm user name."""
    return TENANT_PREFIX + login if USER_RE.match(login or "") else None


def read_allowed(method, path):
    return method in ("GET", "POST") and READ_PATHS.match(path) is not None


def list_tenants(directory):
    try:
        names = os.listdir(directory)
    except FileNotFoundError:
        return []
    return sorted(n for n in names if LISTED_RE.match(n))


class GrafanaKeys:
    """Grafana's identity token keys, fetched again when a token names an unknown one."""

    def __init__(self, url, min_refresh=10.0):
        self.url = url
        self.min_refresh = min_refresh
        self.keys = {}
        self.fetched = 0.0
        self.lock = threading.Lock()

    def _fetch(self):
        with urllib.request.urlopen(self.url, timeout=10) as r:
            doc = json.load(r)
        keys = {}
        for k in doc.get("keys", []):
            if k.get("kty") == "EC" and k.get("crv") == "P-256" and k.get("kid") and k.get("use", "sig") == "sig":
                nums = ec.EllipticCurvePublicNumbers(
                    int.from_bytes(b64url(k["x"]), "big"), int.from_bytes(b64url(k["y"]), "big"), ec.SECP256R1()
                )
                keys[k["kid"]] = nums.public_key()
        return keys

    def get(self, kid):
        with self.lock:
            key = self.keys.get(kid)
            if key is None and time.monotonic() - self.fetched >= self.min_refresh:
                self.fetched = time.monotonic()
                try:
                    self.keys = self._fetch()
                except Exception as e:  # noqa: BLE001 Grafana down: refuse, and try again later
                    log.warning("could not fetch Grafana's keys: %s", e)
                key = self.keys.get(kid)
            return key


def verify_identity(token, keys, org, now=None):
    """The claims of a Grafana identity token, or Denied.

    The token must be ES256-signed by one of Grafana's keys, unexpired, for this
    organization, and name a user (not a service account or an API key).
    """
    if not token:
        raise Denied("no identity token")
    try:
        head_b64, body_b64, sig_b64 = token.split(".")
        head = json.loads(b64url(head_b64))
        claims = json.loads(b64url(body_b64))
        sig = b64url(sig_b64)
    except ValueError as e:
        raise Denied(f"malformed identity token: {e}") from None
    if head.get("alg") != "ES256" or len(sig) != 64:
        raise Denied("identity token is not ES256")
    key = keys.get(head.get("kid"))
    if key is None:
        raise Denied("identity token signed by an unknown key")
    der = encode_dss_signature(int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:], "big"))
    try:
        key.verify(der, f"{head_b64}.{body_b64}".encode(), ec.ECDSA(hashes.SHA256()))
    except InvalidSignature:
        raise Denied("identity token signature does not verify") from None
    now = time.time() if now is None else now
    exp = claims.get("exp")
    if not isinstance(exp, (int, float)) or exp + CLOCK_SKEW < now:
        raise Denied("identity token expired")
    if claims.get("aud") != f"org:{org}":
        raise Denied(f"identity token is for {claims.get('aud')!r}, not org:{org}")
    if claims.get("type") != "user" or not str(claims.get("sub", "")).startswith("user:"):
        raise Denied("identity token does not name a user")
    if claims.get("role") not in ("Admin", "Editor", "Viewer"):
        raise Denied(f"identity token has no organization role ({claims.get('role')!r})")
    return claims


def tenants_for(claims, tenants_dir):
    """The X-Scope-OrgID for the user the claims name."""
    if claims["role"] == "Admin":
        return "|".join(list_tenants(tenants_dir)) or NO_TENANT
    tenant = user_tenant(claims.get("username", ""))
    if tenant is None:
        raise Denied(f"login {claims.get('username')!r} is not a Slurm user name")
    return tenant


def make_handler(cfg, keys):
    loki = urllib.parse.urlsplit(cfg.loki)

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "loki-gate"

        def _refuse(self, code, why):
            log.info("refused %s %s: %s", self.command, self.path.split("?", 1)[0], why)
            body = json.dumps({"error": {403: "forbidden", 502: "Loki did not answer"}.get(code, "error")}).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _serve(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else None
            path = urllib.parse.urlsplit(self.path).path
            if path == "/-/ready" and self.command == "GET":
                self.send_response(200)
                self.send_header("Content-Length", "5")
                self.end_headers()
                self.wfile.write(b"ready")
                return
            if not read_allowed(self.command, path):
                return self._refuse(403, "not a read path")
            try:
                claims = verify_identity(self.headers.get("X-Grafana-Id"), keys, cfg.org)
                scope = tenants_for(claims, cfg.tenants)
            except Denied as e:
                return self._refuse(403, str(e))
            out = {"X-Scope-OrgID": scope}
            for name in ("Accept", "Content-Type"):
                if self.headers.get(name):
                    out[name] = self.headers[name]
            conn = http.client.HTTPConnection(loki.hostname, loki.port or 80, timeout=cfg.timeout)
            try:
                conn.request(self.command, self.path, body=body, headers=out)
                resp = conn.getresponse()
                data = resp.read()
            except OSError as e:
                log.warning("Loki did not answer: %s", e)
                return self._refuse(502, "Loki did not answer")
            finally:
                conn.close()
            self.send_response(resp.status)
            ctype = resp.getheader("Content-Type")
            if ctype:
                self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = do_POST = _serve

        def _no(self):
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            self._refuse(403, "method not allowed")

        do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = _no

        def log_message(self, *args):
            pass

    return Handler


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--listen", default="127.0.0.1:3101")
    p.add_argument("--loki", default="http://127.0.0.1:3100")
    p.add_argument("--grafana", required=True, help="Grafana's base URL, for its signing keys")
    p.add_argument("--tenants", required=True, help="the directory of tenant names the receiver keeps")
    p.add_argument("--org", type=int, default=1)
    p.add_argument("--timeout", type=float, default=120.0)
    cfg = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stdout)
    keys = GrafanaKeys(cfg.grafana.rstrip("/") + "/api/signing-keys/keys")
    host, _, port = cfg.listen.rpartition(":")
    server = http.server.ThreadingHTTPServer((host, int(port)), make_handler(cfg, keys))
    server.daemon_threads = True
    log.info("listening on %s, Loki at %s, Grafana keys from %s", cfg.listen, cfg.loki, keys.url)
    server.serve_forever()


if __name__ == "__main__":
    main()
