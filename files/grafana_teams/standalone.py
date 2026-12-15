"""Provide the monitoring host's dashboard inventory to the LDAP reconciler."""

import json
import logging
import os
import subprocess
from pathlib import Path

from grafana_teams import slurm_dashboards as boards

ROOT = Path("/etc/vantage/grafana-reconciler")
BINARY = "/usr/bin/vantage-grafana-reconciler"
SERVICE = "vantage-grafana-reconciler.service"

logger = logging.getLogger(__name__)


def inventory(grafana, teams, client_id, owner_name):
    owner, reason = boards.owner_team(teams, client_id, owner_name)
    if owner is None:
        raise ValueError(reason)
    cluster = boards.cluster_name_from_client_id(client_id)
    desired = boards.load_dashboards(
        cluster,
        profiling=grafana.datasource_exists(boards.INFLUXDB_DATASOURCE_UID),
        logs=grafana.datasource_exists(boards.LOKI_DATASOURCE_UID),
    )
    # As the Python writer does: a board whose uid Grafana would refuse is left out and
    # reported, and the others are still handed over.
    for uid in [uid for uid in desired if not boards.uid_fits(uid)]:
        logger.warning("grafana_teams: dashboard uid %r is longer than 40 characters; not exported", uid)
        del desired[uid]
    if not desired:
        raise ValueError("empty dashboard inventory")
    files = {}
    declarations = []
    for index, dashboard in enumerate(desired.values()):
        name = f"{index}.json"
        files[name] = dashboard
        declarations.append(
            {"file": name, "teamID": owner.id, "folder": ["slurm", cluster], "management": "managed"}
        )
    files["inventory.yaml"] = {
        "apiVersion": "vantage.io/v1alpha1",
        "kind": "GrafanaDashboardInventory",
        "dashboards": declarations,
    }
    return {name: json.dumps(data, sort_keys=True) for name, data in files.items()}


def publish(cfg, grafana, teams):
    """Stop before changing any input. Preserve Go's absence counters on unchanged ticks."""
    files = inventory(grafana, teams, cfg.client_id, cfg.owner_team)
    directory = ROOT / "dashboards"
    directory.mkdir(mode=0o755, exist_ok=True)
    changed = {
        directory / name: text
        for name, text in files.items()
        if not (directory / name).exists() or (directory / name).read_text() != text
    }
    apply = cfg.mode == "apply"
    # LoadCredential snapshots the token at service start. Keep a marker until
    # a successful restart, including if a previous tick was interrupted.
    marker = cfg.state_dir / "loaded-token"
    token = str((cfg.state_dir / "token").stat().st_mtime_ns)
    if apply and (changed or not marker.exists() or marker.read_text() != token):
        subprocess.run(["systemctl", "stop", SERVICE], check=True)
    for path, text in changed.items():
        tmp = path.with_suffix(".tmp")
        tmp.write_text(text)
        tmp.chmod(0o644)
        os.replace(tmp, path)
    subprocess.run([BINARY, "validate", "--config", ROOT / "config.yaml"], check=True, cwd=cfg.state_dir)
    if apply:
        subprocess.run(["systemctl", "start", SERVICE], check=True)
        marker.write_text(token)
    return len(files) - 1
