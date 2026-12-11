#!/bin/bash
# The Grafana teams sync's dashboard pass against a real Grafana, and the job
# panel the console embeds, opened in a browser as the console would. Run by
# tests/prove_observability.sh once its Grafana is up with job logs on and
# Loki holds its jobs (4242 by alice, 4343 by bob):
#   tests/prove_grafana_layout.sh <user> <node> <monitor> <port> <key> <admin-token> <alice-token>
# The tokens are the Vantage tokens Grafana signs users in with (header
# X-JWT-Assertion), as the auth proxy sends them. It uses a cluster of its own
# ("layout") and two teams of its own, and removes them all when done, so the
# proof's own dashboards are untouched. The browser part needs chromium; without
# it, it is skipped and says so.
set -euo pipefail
user=$1 node=$2 mon=$3 port=$4 key=$5 admin_token=$6 alice_token=$7
here=$(cd "$(dirname "$0")" && pwd)
ssh_opts=(-p "$port" -i "$key" -o StrictHostKeyChecking=accept-new -o BatchMode=yes)
# shellcheck disable=SC2029 # the commands are meant for the remote shell
on() { local h=$1; shift; ssh "${ssh_opts[@]}" "$user@$h" "$@"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
: "$node"

tar -C "$here/../files" -cf - --exclude=__pycache__ grafana_teams \
  | on "$mon" 'rm -rf /tmp/proof-grafana-teams && mkdir -p /tmp/proof-grafana-teams && tar -C /tmp/proof-grafana-teams -xf -'

# sync STEP: one pass of the team sync's code, run on the monitoring machine as
# the Grafana admin, then what Grafana holds, checked against vdeployer's layout.
sync() {
  on "$mon" "sudo python3 -I - $1" <<'PY'
import json, subprocess, sys
sys.path.insert(0, "/tmp/proof-grafana-teams")
from grafana_teams.grafana_api import GrafanaClient
from grafana_teams.http import Http
from grafana_teams.reconcile import reconcile_teams
from grafana_teams.slurm_dashboards import publish_slurm_dashboards, restrict_admin_folder
from grafana_teams.vantage_api import Member, Team

step = sys.argv[1]
addr = subprocess.run(["sh", "-c", "ip -o route get 1.1.1.1 | sed -n 's/.* src \\([^ ]*\\).*/\\1/p'"], capture_output=True, text=True).stdout.strip()
password = open("/var/lib/terraform-vantage-agents/monitoring/grafana-admin-password").read().strip()
http = Http(f"http://{addr}:3000", basic=("admin", password))
g = GrafanaClient(http)
CLIENT = "layout-f007be17-2786-4577-aa91-c3836447feea"
BAR = Team(id="0c74b106-ff6a-4166-835a-9f65ac0d6e02", name="layout-bar", members=[Member(username="alice")])
BOO = Team(id="7a1de98a-7f8f-4907-8862-4018ee6e37b2", name="layout-boo")
KINDS = ["cluster-overview", "partitions", "nodes", "jobs", "scheduler", "users-accounts", "job-profiling", "cluster-logging", "job-logs"]
BOARDS = sorted(f"slurm-layout-{k}" for k in KINDS)

def get(path, **params):
    return http.request("GET", path, params=params or None)[1]

def folder(uid):
    f = g.find_folder(uid)
    return None if f is None else (f["title"], f.get("parentUid") or None)

def boards_in(uid):
    return sorted(d["uid"] for d in get("/api/search", folderUIDs=uid, type="dash-db", limit=5000) if d["uid"].startswith("slurm-layout-"))

def check(cond, what):
    if not cond:
        sys.exit(f"{step}: {what}")

if step == "owner":
    teams = [BAR, BOO]
    reconcile_teams(g, teams)
    r = publish_slurm_dashboards(g, teams, CLIENT, "layout-bar")
    check(r.dashboards_folder == "0c74b106-slurm-layout" and r.dashboards_published == 9, r)
    check(folder(BAR.id) == ("layout-bar", None), folder(BAR.id))
    check(folder("0c74b106-slurm") == ("slurm", BAR.id), folder("0c74b106-slurm"))
    check(folder("0c74b106-slurm-layout") == ("layout", "0c74b106-slurm"), folder("0c74b106-slurm-layout"))
    check(boards_in("0c74b106-slurm-layout") == BOARDS, boards_in("0c74b106-slurm-layout"))
    # Nothing else under either team: no develop/ or kubernetes/ folders.
    check([f["uid"] for f in g.child_folders(BAR.id)] == ["0c74b106-slurm"], g.child_folders(BAR.id))
    check(g.child_folders(BOO.id) == [], g.child_folders(BOO.id))
    acl = {(i.get("team") or i.get("role") or "user", i["permissionName"]) for i in get(f"/api/folders/{BAR.id}/permissions") if not i.get("inherited")}
    check(("layout-bar", "Edit") in acl and not {"Viewer", "Editor"} & {a for a, _ in acl}, acl)
    again = publish_slurm_dashboards(g, teams, CLIENT, "layout-bar")
    check(again.dashboards_published == 0 and again.dashboards_unchanged == 9, again)
    print("owner layout-bar: layout-bar/slurm/layout holds the 9 boards; a second pass writes nothing")
elif step == "move":
    r = publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "layout-boo")
    check(r.dashboard_folders_removed == 2 and boards_in("7a1de98a-slurm-layout") == BOARDS, r)
    check(folder("0c74b106-slurm") is None and folder("0c74b106-slurm-layout") is None, "the old owner's folders are left")
    r = publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "")
    check(r.dashboards_folder == "vantage-administrator" and r.owner_missing.startswith("several teams"), r)
    check(boards_in("vantage-administrator") == BOARDS and folder("7a1de98a-slurm") is None, boards_in("vantage-administrator"))
    restrict_admin_folder(g)
    acl = [(i.get("role"), i["permissionName"]) for i in get("/api/folders/vantage-administrator/permissions") if not i.get("inherited")]
    check(acl == [("Admin", "Admin")], acl)
    r = publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "layout-bar")
    check(boards_in("0c74b106-slurm-layout") == BOARDS and boards_in("vantage-administrator") == [], r)
    print("owner change: the boards follow and the old folders go; no owner: Administrator, Admin role only; back to layout-bar")
elif step == "clean":
    for d in get("/api/search", tag="vantage-managed", type="dash-db", limit=5000):
        if d["uid"].startswith("slurm-layout-"):
            g.delete_dashboard(d["uid"])
    for uid in ("0c74b106-slurm-layout", "0c74b106-slurm", "7a1de98a-slurm-layout", "7a1de98a-slurm", BAR.id, BOO.id):
        g.delete_folder(uid)
    for t in g.list_teams():
        if t.name in (BAR.name, BOO.name):
            g.delete_team(t.team_id)
    check(not [d for d in get("/api/search", limit=5000) if "layout" in json.dumps(d)], "something of the layout run is left")
    print("removed")
PY
}

sync owner || fail "the first pass"
sync move || fail "the owner change"

# The console embeds a job's output as Grafana's solo panel: the Cluster Logging
# board's panel 27 (vdeployer's numbering), with the job id in var-log_job. A
# local proxy stands in for the auth proxy: it serves Grafana under /grafana/
# and signs every request in with the user's Vantage token.
browser=$(command -v chromium || command -v chromium-browser || command -v google-chrome || true)
if [ -z "$browser" ]; then
  echo "no chromium: the embedded panel is not checked in a browser"
else
  work=$(mktemp -d)
  trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT
  cat >"$work/proxy.py" <<'PY'
import http.client, http.server, sys
upstream, listen, token = sys.argv[1], int(sys.argv[2]), sys.argv[3]
HOP = {"connection", "keep-alive", "transfer-encoding", "upgrade", "content-length", "content-encoding"}
class P(http.server.BaseHTTPRequestHandler):
    def _go(self):
        path = self.path[len("/grafana"):] if self.path.startswith("/grafana") else self.path
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)) or None
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP | {"host", "accept-encoding"}}
        headers["X-JWT-Assertion"] = token
        c = http.client.HTTPConnection(upstream, timeout=60)
        c.request(self.command, path or "/", body=body, headers=headers)
        r = c.getresponse()
        data = r.read()
        self.send_response(r.status)
        for k, v in r.getheaders():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    do_GET = do_POST = do_PUT = do_DELETE = _go
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", listen), P).serve_forever()
PY
  python3 -I "$work/proxy.py" "$mon:3000" 18099 "$admin_token" &
  python3 -I "$work/proxy.py" "$mon:3000" 18100 "$alice_token" &
  sleep 1
  # solo PROXY-PORT JOB [PANEL]: the panel's page as the browser renders it.
  solo() {
    timeout 120 "$browser" --headless=new --disable-gpu --no-first-run --window-size=1200,800 --virtual-time-budget=25000 --dump-dom \
      "http://localhost:$1/grafana/d-solo/slurm-layout-cluster-logging?orgId=1&panelId=${3:-27}&var-log_job=$2&from=now-6h&to=now" 2>/dev/null
  }
  page=$(solo 18099 4242)
  grep -q 'proof line from job 4242' <<<"$page" || { printf '%s\n' "$page" | tail -c 3000; fail "the admin's embedded panel does not show job 4242's output"; }
  grep -q 'proof line from job 4343' <<<"$page" && fail "the panel for job 4242 shows job 4343's output"
  grep -q 'proof line from job 4343' <<<"$(solo 18099 4343)" || fail "the admin's embedded panel does not show job 4343's output"
  grep -qi 'panel not found\|panel with id 999 not found' <<<"$(solo 18099 4242 999)" || echo "(note: an unknown panel id does not say so in the page)"
  page=$(solo 18100 4242)
  grep -q 'proof line from job 4242' <<<"$page" || { printf '%s\n' "$page" | tail -c 3000; fail "alice's embedded panel does not show her job 4242"; }
  grep -q 'proof line from job 4343' <<<"$(solo 18100 4343)" && fail "alice's embedded panel shows bob's job 4343"
  echo "the embedded job panel: the admin sees any job's output, alice her own job's and not bob's"
fi

sync clean || fail "cleaning up"
