# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""Regenerate files/grafana_teams/dashboards/ from a vdeployer checkout.

The Slurm boards the team sync publishes are vdeployer's own, built by every
component that files a board in a Slurm cluster's folder
(SlurmDashboardsComponent, SlurmJobsUserActivityDashboardComponent,
SlurmClusterLoggingDashboardComponent, SlurmLogsDashboardComponent) for a
cluster named ``__CLUSTER__`` (the sync puts the real name in every string).
vdeployer's Job Logs board is left out: it is this module's own job-logs
board, adapted to Kubernetes, and vdeployer builds it for this exporter only
when asked to. Three things differ on this platform and are rewritten here,
nothing else:

* InfluxDB: vdeployer runs one per cluster (uid ``influxdb-<cluster>``); this
  module provisions one, uid ``influxdb``.
* Loki scope: vdeployer fixes every log query to the cluster's Kubernetes
  namespace. Here Loki holds this cluster's logs alone, as service
  ``slurm-jobs``, so that is the scope; ``slurm="true"`` is a pod label
  vdeployer's log shipper adds and this one has no pods to add it from.
  The logs boards select by ``slurm="true"`` alone, so that becomes the scope too.
* Log volume split: by ``node`` (the machine) where vdeployer splits by pod.

Panel ids, uids, titles, variables and layout are vdeployer's, so a console
link or an embedded panel (``/d-solo/<uid>?panelId=<n>``) is the same on
either kind of cluster.

Run from a vdeployer checkout's workspace root:

    uv run --frozen --package vdeployer python -I \\
        <this repo>/tools/export_slurm_dashboards.py <this repo>/files/grafana_teams/dashboards <vdeployer commit>
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from vdeployer.deployment_components.dashboards.slurm_cluster_logging_dashboards import (
    SlurmClusterLoggingDashboardComponent,
)
from vdeployer.deployment_components.dashboards.slurm_dashboards import SlurmDashboardsComponent
from vdeployer.deployment_components.dashboards.slurm_jobs_dashboards import (
    SlurmJobsUserActivityDashboardComponent,
)
from vdeployer.deployment_components.dashboards.slurm_logs_dashboards import SlurmLogsDashboardComponent

CLUSTER = "__CLUSTER__"
NAMESPACE = "__NAMESPACE__"
LOKI_SCOPE = 'service_name="slurm-jobs"'
REWRITES = (
    (f'namespace="{NAMESPACE}", slurm="true"', LOKI_SCOPE),
    (f'namespace="{NAMESPACE}"', LOKI_SCOPE),
    ('slurm="true"', LOKI_SCOPE),
    ("sum by (pod)", "sum by (node)"),
    ("{{pod}}", "{{node}}"),
    ("Log Lines by Pod", "Log Lines by Node"),
    ("Error Lines by Pod", "Error Lines by Node"),
    (f"influxdb-{CLUSTER}", "influxdb"),
    (f"InfluxDB ({CLUSTER})", "influxdb"),
)


def _rewrite(value):
    if isinstance(value, str):
        for old, new in REWRITES:
            value = value.replace(old, new)
        return value
    if isinstance(value, list):
        return [_rewrite(v) for v in value]
    if isinstance(value, dict):
        return {k: _rewrite(v) for k, v in value.items()}
    return value


def boards() -> list[tuple[str, dict]]:
    # Unscoped metrics (one cluster per Prometheus here) and no Job Logs links:
    # the class defaults vdeployer keeps for this exporter.
    metrics = object.__new__(SlurmDashboardsComponent)
    metrics._cluster_name = CLUSTER
    metrics._folder_name = CLUSTER
    metrics._profiling_enabled = True
    user_activity = object.__new__(SlurmJobsUserActivityDashboardComponent)
    user_activity._cluster_name = CLUSTER
    logging = object.__new__(SlurmClusterLoggingDashboardComponent)
    logging._cluster_name = CLUSTER
    logging._folder_name = CLUSTER
    logging.slurm_namespace = NAMESPACE
    logs = object.__new__(SlurmLogsDashboardComponent)
    logs._cluster_name = CLUSTER
    built = (
        metrics.get_dashboards()
        + user_activity.get_dashboards()
        + logging.get_dashboards()
        + logs.get_dashboards()
    )
    return [(uid.removeprefix(f"slurm-{CLUSTER}-"), _rewrite(board)) for uid, _folder, board in built]


def main(out_dir: str, commit: str) -> int:
    out = Path(out_dir)
    kinds = []
    for kind, board in boards():
        text = json.dumps(board, indent=2, sort_keys=True) + "\n"
        if NAMESPACE in text or "influxdb-" in text:
            raise SystemExit(f"{kind}: an unrewritten vdeployer-only value is left")
        (out / f"{kind}.json").write_text(text)
        kinds.append(kind)
    (out / "SOURCE").write_text(
        f"vdeployer {commit}: SlurmDashboardsComponent, SlurmJobsUserActivityDashboardComponent,"
        " SlurmClusterLoggingDashboardComponent and SlurmLogsDashboardComponent,"
        " exported by tools/export_slurm_dashboards.py\n"
        f"kinds: {', '.join(kinds)}\n"
    )
    print("\n".join(kinds))
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:3]))
