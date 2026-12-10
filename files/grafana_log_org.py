#!/usr/bin/env python3
"""Keep Slurm job logs to Grafana admins: a Grafana organization of their own.

Grafana OSS cannot limit a data source to some users: every member of an
organization can send any query to any of its data sources (/api/ds/query),
dashboards or not. So the Loki data source, which holds every user's job
output, lives in an organization of its own, "Slurm job logs", and only
Grafana server admins (the grafana:admin role on the cluster's client, mapped
by auth.jwt) are its members.

Each run, idempotent:
  1. the organization exists;
  2. its Loki data source (uid loki) and the job logs dashboard are in place;
  3. its members are exactly the server admins, as Admin; anyone else is removed.

Users appear in Grafana at their first sign-in, so a timer runs this every
minute. It talks to Grafana as the built-in admin, whose password is in a
root-only file. Standard library only.

Usage: grafana_log_org.py --grafana URL --password-file FILE --loki URL --dashboard FILE
"""

import argparse
import base64
import json
import sys
import urllib.error
import urllib.parse
import urllib.request

ORG_NAME = "Slurm job logs"
ADMIN = "admin"


class Grafana:
    def __init__(self, url, password):
        self.url = url.rstrip("/")
        token = base64.b64encode(f"{ADMIN}:{password}".encode()).decode()
        self.auth = f"Basic {token}"

    def call(self, method, path, body=None, org=None, allow=()):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.url + path, data=data, method=method)
        req.add_header("Authorization", self.auth)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        if org is not None:
            req.add_header("X-Grafana-Org-Id", str(org))
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                raw = r.read()
                return r.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as e:
            if e.code in allow:
                return e.code, None
            detail = e.read().decode(errors="replace")[:300]
            raise SystemExit(f"grafana_log_org: {method} {path}: HTTP {e.code} {detail}") from None


def ensure_org(g):
    status, body = g.call("GET", "/api/orgs/name/" + urllib.parse.quote(ORG_NAME), allow=(404,))
    if status == 200:
        return body["id"]
    _, body = g.call("POST", "/api/orgs", {"name": ORG_NAME})
    return body["orgId"]


def ensure_datasource(g, org, loki):
    want = {
        "name": "loki", "uid": "loki", "type": "loki", "access": "proxy", "url": loki,
        "isDefault": True, "jsonData": {"maxLines": 5000},
    }
    status, have = g.call("GET", "/api/datasources/uid/loki", org=org, allow=(404,))
    if status == 404:
        g.call("POST", "/api/datasources", want, org=org)
    elif have.get("url") != loki or have.get("type") != "loki":
        g.call("PUT", "/api/datasources/uid/loki", {**want, "id": have["id"]}, org=org)


def ensure_dashboard(g, org, path):
    with open(path, encoding="utf-8") as f:
        dash = json.load(f)
    dash.pop("id", None)
    status, have = g.call("GET", "/api/dashboards/uid/" + dash["uid"], org=org, allow=(404,))
    if status == 200 and have["dashboard"].get("vantage_version") == dash.get("vantage_version"):
        return
    g.call("POST", "/api/dashboards/db", {"dashboard": dash, "overwrite": True}, org=org)


def server_admins(g):
    out, page = {}, 1
    while True:
        _, users = g.call("GET", f"/api/users?perpage=500&page={page}")
        for u in users:
            if u.get("isAdmin") and u["login"] != ADMIN:
                out[u["id"]] = u["login"]
        if len(users) < 500:
            return out
        page += 1


def sync_members(g, org):
    admins = server_admins(g)
    _, members = g.call("GET", f"/api/orgs/{org}/users")
    have = {m["userId"]: m for m in members}
    added = removed = 0
    for uid, login in admins.items():
        if uid not in have:
            g.call("POST", f"/api/orgs/{org}/users", {"loginOrEmail": login, "role": "Admin"})
            added += 1
        elif have[uid]["role"] != "Admin":
            g.call("PATCH", f"/api/orgs/{org}/users/{uid}", {"role": "Admin"})
    for uid, m in have.items():
        if uid not in admins and m["login"] != ADMIN:
            g.call("DELETE", f"/api/orgs/{org}/users/{uid}")
            removed += 1
    return len(admins), added, removed


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--grafana", required=True)
    p.add_argument("--password-file", required=True)
    p.add_argument("--loki", required=True)
    p.add_argument("--dashboard", required=True)
    a = p.parse_args()
    with open(a.password_file, encoding="utf-8") as f:
        g = Grafana(a.grafana, f.read().strip())
    org = ensure_org(g)
    ensure_datasource(g, org, a.loki)
    ensure_dashboard(g, org, a.dashboard)
    n, added, removed = sync_members(g, org)
    print(f"grafana_log_org: org {org} '{ORG_NAME}': {n} admins, {added} added, {removed} removed", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
