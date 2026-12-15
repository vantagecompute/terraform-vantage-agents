#!/usr/bin/env python3
"""Unit checks for the Grafana teams sync's dashboard pass (files/grafana_teams/slurm_dashboards.py)
against an in-memory Grafana: vdeployer's folder layout, the Administrator fallback without an
owner, pruning, the log boards, and the Cluster Logging board's embeddable job panel.

The real Grafana is covered by tests/prove_grafana_layout.sh.

Run: python3 -I tests/test_grafana_teams.py
"""

import json
import os
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "files"))

from grafana_teams import slurm_dashboards as sd  # noqa: E402
from grafana_teams.vantage_api import Team  # noqa: E402

CLIENT = "terraformtest-f007be17-2786-4577-aa91-c3836447feea"
CLUSTER = "terraformtest"
BAR = Team(id="0c74b106-ff6a-4166-835a-9f65ac0d6e02", name="bar")
BOO = Team(id="7a1de98a-7f8f-4907-8862-4018ee6e37b2", name="boo")
OPS = Team(id="dd2f9db4-9922-4fa0-bb82-50064c46135e", name="slurm-operator")
METRIC_KINDS = [
    "cluster-overview",
    "partitions",
    "nodes",
    "jobs",
    "jobs-user-activity",
    "scheduler",
    "users-accounts",
]
LOG_KINDS = ["cluster-logging", "logs-overview", "logs-components", "job-logs"]
KINDS_ALL = [*METRIC_KINDS, "job-profiling", *LOG_KINDS]
#: The console's SLURM_DASHBOARD_KINDS (vantage-ui src/commons/helpers/grafanaTeamFolder.ts).
CONSOLE_KINDS = [*METRIC_KINDS, "job-profiling", "cluster-logging", "logs-overview", "logs-components"]

TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


class FakeGrafana:
    """The GrafanaClient calls the dashboard pass makes, over dicts."""

    def __init__(self, teams=(), datasources=("prometheus", "influxdb", "loki")):
        self.folders = {"vantage-administrator": {"uid": "vantage-administrator", "title": "Administrator", "parentUid": None}}
        for team in teams:
            self.folders[team.id] = {"uid": team.id, "title": team.name, "parentUid": None}
        self.boards = {}
        self.datasources = set(datasources)
        self.acl = {"vantage-administrator": [
            {"userId": 2, "permission": 4},
            {"role": "Viewer", "permission": 1},
            {"role": "Editor", "permission": 2},
        ]}
        self.writes = 0
        self.refuse_delete = set()

    # folders
    def find_folder(self, uid):
        return dict(self.folders[uid]) if uid in self.folders else None

    def create_folder(self, uid, title, *, parent_uid=None):
        assert uid not in self.folders, uid
        assert parent_uid is None or parent_uid in self.folders, parent_uid
        assert len(uid) <= 40, uid
        self.folders[uid] = {"uid": uid, "title": title, "parentUid": parent_uid}

    def move_folder(self, uid, parent_uid):
        self.folders[uid]["parentUid"] = parent_uid

    def update_folder_title(self, uid, title):
        self.folders[uid]["title"] = title

    def child_folders(self, uid):
        return [dict(f) for f in self.folders.values() if f["parentUid"] == uid]

    def folder_has_contents(self, uid):
        return any(f["parentUid"] == uid for f in self.folders.values()) or any(
            b["folderUid"] == uid for b in self.boards.values()
        )

    def delete_folder(self, uid):
        assert not self.folder_has_contents(uid), f"deleting non-empty {uid}"
        self.folders.pop(uid, None)

    def try_delete_folder(self, uid):
        if uid in self.refuse_delete:
            return False
        self.delete_folder(uid)
        return True

    # dashboards
    def dashboards_by_tag(self, tag):
        return [
            {"uid": uid, "folderUid": b["folderUid"], "tags": list(b["dashboard"].get("tags", []))}
            for uid, b in self.boards.items()
            if tag in b["dashboard"].get("tags", [])
        ]

    def upsert_dashboard(self, dashboard, *, folder_uid):
        assert folder_uid in self.folders, folder_uid
        self.boards[dashboard["uid"]] = {"dashboard": json.loads(json.dumps(dashboard)), "folderUid": folder_uid}
        self.writes += 1

    def delete_dashboard(self, uid):
        self.boards.pop(uid, None)

    def dashboard_exists(self, uid):
        return uid in self.boards

    def datasource_exists(self, uid):
        return uid in self.datasources

    # permissions
    def folder_permissions(self, uid):
        return [dict(i) for i in self.acl.get(uid, [])]

    def set_folder_permissions(self, uid, items):
        self.acl[uid] = [dict(i) for i in items]

    # views
    def tree(self):
        """``{folder uid: (title, parent uid, sorted board uids)}``."""
        return {
            uid: (f["title"], f["parentUid"], sorted(b for b, v in self.boards.items() if v["folderUid"] == uid))
            for uid, f in self.folders.items()
        }


def uids(kinds):
    return sorted(f"slurm-{CLUSTER}-{k}" for k in kinds)


@test
def owner_gets_vdeployers_tree():
    g = FakeGrafana([BAR, OPS])
    r = sd.publish_slurm_dashboards(g, [BAR, OPS], CLIENT, "bar")
    assert r.owner_missing == "" and r.dashboards_published == len(KINDS_ALL) and r.dashboard_folders_created == 2, r
    assert r.dashboards_folder == "0c74b106-slurm-terraformtest", r
    assert g.tree() == {
        "vantage-administrator": ("Administrator", None, []),
        BAR.id: ("bar", None, []),
        OPS.id: ("slurm-operator", None, []),
        "0c74b106-slurm": ("slurm", BAR.id, []),
        "0c74b106-slurm-terraformtest": ("terraformtest", "0c74b106-slurm", uids(KINDS_ALL)),
    }, g.tree()
    for b in g.boards.values():
        tags = b["dashboard"]["tags"]
        assert "vantage-managed" in tags and any(t.startswith("vantage-sha-") for t in tags), tags
        assert "__CLUSTER__" not in json.dumps(b["dashboard"])
    # A second tick writes nothing.
    writes = g.writes
    r = sd.publish_slurm_dashboards(g, [BAR, OPS], CLIENT, "bar")
    assert g.writes == writes and r.dashboards_unchanged == len(KINDS_ALL) and r.dashboards_published == 0, r


@test
def a_uid_grafana_would_refuse_is_skipped():
    # A 16-character name: slurm-<name>-jobs-user-activity is 41 characters, the rest fit.
    g = FakeGrafana([BAR])
    r = sd.publish_slurm_dashboards(g, [BAR], "charmed-hpc-mikr-5bae79c7-1a10-49cd-9e74-41448c4d9439", "")
    assert r.dashboards_skipped == 1 and r.dashboards_published == len(KINDS_ALL) - 1, r
    assert "slurm-charmed-hpc-mikr-jobs-user-activity" not in g.boards
    assert all(len(uid) <= 40 for uid in g.boards), sorted(g.boards)


@test
def titles_and_links_are_vdeployers():
    g = FakeGrafana([BAR])
    sd.publish_slurm_dashboards(g, [BAR], CLIENT, "")
    titles = {uid: b["dashboard"]["title"] for uid, b in g.boards.items()}
    assert titles == {
        "slurm-terraformtest-cluster-overview": "terraformtest - Cluster Overview",
        "slurm-terraformtest-partitions": "terraformtest - Partitions Deep Dive",
        "slurm-terraformtest-nodes": "terraformtest - Node Health & Resources",
        "slurm-terraformtest-jobs": "terraformtest - Job Analytics",
        "slurm-terraformtest-jobs-user-activity": "terraformtest - Jobs User Activity",
        "slurm-terraformtest-scheduler": "terraformtest - Scheduler & Backfill",
        "slurm-terraformtest-users-accounts": "terraformtest - Users & Accounts",
        "slurm-terraformtest-job-profiling": "terraformtest - Job Profiling",
        "slurm-terraformtest-cluster-logging": "terraformtest - Cluster Logging",
        "slurm-terraformtest-logs-overview": "terraformtest - Logs Overview",
        "slurm-terraformtest-logs-components": "terraformtest - Logs by Component",
        "slurm-terraformtest-job-logs": "terraformtest - Job Logs",
    }, titles
    # As in vdeployer: the metric boards and Job Logs link to Cluster Logging; the boards
    # its other components build carry no links.
    linkless = ("cluster-logging", "jobs-user-activity", "logs-overview", "logs-components")
    for uid, b in g.boards.items():
        links = b["dashboard"].get("links") or []
        if uid.removeprefix("slurm-terraformtest-") in linkless:
            assert links == [], (uid, links)
            continue
        assert [link["url"] for link in links] == ["/d/slurm-terraformtest-cluster-logging"], (uid, links)


def _panels(board):
    for p in board["panels"]:
        yield p
        yield from p.get("panels", [])


@test
def cluster_logging_job_panel_is_embeddable():
    """The panel the console embeds: /d-solo/slurm-<cluster>-cluster-logging?panelId=27&var-log_job=<id>."""
    board = sd.load_dashboards(CLUSTER, profiling=False, logs=True)["slurm-terraformtest-cluster-logging"]
    by_id = {p["id"]: p for p in _panels(board)}
    assert len(by_id) == 28 and sorted(by_id) == list(range(1, 29)), sorted(by_id)
    job = by_id[27]
    assert job["type"] == "logs" and job["title"] == "Job Output: $log_job", job["title"]
    expr = job["targets"][0]["expr"]
    assert expr == '{service_name="slurm-jobs", slurm_component="job"} | slurm_job_id="${log_job:percentencode}" |~ "(?i)${log_search:percentencode}"', expr
    assert job["datasource"] == {"type": "loki", "uid": "loki"}
    names = [v["name"] for v in board["templating"]["list"]]
    assert names == ["log_search", "log_job"], names
    # Every query is scoped to this cluster's job logs service; nothing of vdeployer's namespace is left.
    text = json.dumps(board)
    assert "namespace=" not in text and 'slurm="true"' not in text


@test
def no_owner_files_boards_in_administrator_and_prunes_team_folders():
    g = FakeGrafana([BAR, BOO])
    sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "bar")
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "")
    assert r.owner_missing.startswith("several teams (bar, boo)"), r
    assert r.dashboards_folder == "vantage-administrator" and r.dashboard_folders_removed == 2, r
    assert g.tree() == {
        "vantage-administrator": ("Administrator", None, uids(KINDS_ALL)),
        BAR.id: ("bar", None, []),
        BOO.id: ("boo", None, []),
    }, g.tree()


@test
def owner_change_moves_boards_and_prunes_old_folders():
    g = FakeGrafana([BAR, BOO])
    sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "bar")
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "boo")
    assert r.dashboards_published == len(KINDS_ALL) and r.dashboard_folders_created == 2 and r.dashboard_folders_removed == 2, r
    tree = g.tree()
    assert "0c74b106-slurm" not in tree and "0c74b106-slurm-terraformtest" not in tree, tree
    assert tree["7a1de98a-slurm-terraformtest"] == ("terraformtest", "7a1de98a-slurm", uids(KINDS_ALL)), tree


@test
def a_folder_holding_someone_elses_board_is_kept():
    g = FakeGrafana([BAR, BOO])
    sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "bar")
    g.upsert_dashboard({"uid": "hand-made", "title": "mine", "tags": []}, folder_uid="0c74b106-slurm-terraformtest")
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "boo")
    assert r.dashboard_folders_removed == 0, r
    assert g.tree()["0c74b106-slurm-terraformtest"][2] == ["hand-made"], g.tree()
    # A folder that only looks like a cluster folder (its uid is not its title's) is never touched.
    g.boards.pop("hand-made")
    g.folders["0c74b106-slurm-terraformtest"]["title"] = "renamed by hand"
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "boo")
    assert "0c74b106-slurm-terraformtest" in g.folders and r.dashboard_folders_removed == 0, r


@test
def an_owner_that_no_longer_matches_leaves_everything_in_place():
    """vdeployer keeps a board whose owner it cannot resolve: a failed lookup, not a reason to move."""
    g = FakeGrafana([BAR, BOO])
    sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "bar")
    before, writes = g.tree(), g.writes
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "renamed")
    assert r.owner_missing == "grafana-owner-team 'renamed' is not one of this cluster's teams", r
    assert g.tree() == before and g.writes == writes and r.dashboard_folders_removed == 0, r


@test
def a_folder_grafana_will_not_delete_is_kept_and_the_pass_goes_on():
    """A folder holding alert rules: Grafana refuses the delete; the pass carries on."""
    g = FakeGrafana([BAR, BOO])
    sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "bar")
    g.refuse_delete.add("0c74b106-slurm-terraformtest")
    r = sd.publish_slurm_dashboards(g, [BAR, BOO], CLIENT, "boo")
    assert r.dashboard_folders_removed == 0 and r.dashboards_published == len(KINDS_ALL), r
    assert "0c74b106-slurm-terraformtest" in g.folders and "0c74b106-slurm" in g.folders


@test
def boards_follow_the_data_sources():
    g = FakeGrafana([BAR], datasources=("prometheus",))
    sd.publish_slurm_dashboards(g, [BAR], CLIENT, "")
    assert sorted(g.boards) == uids(METRIC_KINDS), sorted(g.boards)
    g.datasources |= {"influxdb", "loki"}
    sd.publish_slurm_dashboards(g, [BAR], CLIENT, "")
    assert sorted(g.boards) == uids(KINDS_ALL), sorted(g.boards)
    g.datasources -= {"loki"}
    r = sd.publish_slurm_dashboards(g, [BAR], CLIENT, "")
    assert r.dashboards_removed == len(LOG_KINDS) and sorted(g.boards) == uids([*METRIC_KINDS, "job-profiling"]), (r, sorted(g.boards))


@test
def the_old_general_job_logs_board_is_retired():
    g = FakeGrafana([BAR])
    g.boards["vantage-slurm-job-logs"] = {"dashboard": {"uid": "vantage-slurm-job-logs", "tags": ["slurm", "logs"]}, "folderUid": None}
    r = sd.publish_slurm_dashboards(g, [BAR], CLIENT, "")
    assert "vantage-slurm-job-logs" not in g.boards and r.dashboards_removed == 1, r


@test
def administrator_is_admin_role_only():
    g = FakeGrafana([BAR])
    assert sd.restrict_admin_folder(g) is True
    assert g.acl["vantage-administrator"] == [{"role": "Admin", "permission": 4}], g.acl
    assert sd.restrict_admin_folder(g) is False


@test
def shipped_boards_are_well_formed():
    folder = os.path.join(HERE, "..", "files", "grafana_teams", "dashboards")
    names = sorted(f[:-5] for f in os.listdir(folder) if f.endswith(".json"))
    assert names == sorted(KINDS_ALL), names
    assert list(sd.KINDS) == KINDS_ALL
    # Every board the console links to is published.
    assert set(CONSOLE_KINDS) <= set(sd.KINDS), set(CONSOLE_KINDS) - set(sd.KINDS)
    for kind in KINDS_ALL:
        board = json.load(open(os.path.join(folder, f"{kind}.json")))
        assert board["uid"] == f"slurm-__CLUSTER__-{kind}", board["uid"]
        ids = [p["id"] for p in _panels(board)]
        text = json.dumps(board)
        # Loki here holds this cluster's logs alone, as service slurm-jobs; no pod or namespace.
        for k8s_only in ('slurm=\\"true\\"', "namespace=", "__NAMESPACE__", "influxdb-"):
            assert k8s_only not in text, (kind, k8s_only)
        assert len(ids) == len(set(ids)), (kind, ids)
    # Profiling samples are 10 to 30 s apart: short ranges must still draw them.
    for path in (os.path.join(folder, "job-profiling.json"),
                 os.path.join(HERE, "..", "files", "grafana", "dashboards", "job_profiling.json")):
        series = [p for p in _panels(json.load(open(path))) if p["type"] == "timeseries"]
        assert len(series) == 9, (path, len(series))
        for p in series:
            custom = p["fieldConfig"]["defaults"]["custom"]
            assert custom["spanNulls"] == 120000 and custom["showPoints"] == "auto", (path, p["id"], custom)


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
