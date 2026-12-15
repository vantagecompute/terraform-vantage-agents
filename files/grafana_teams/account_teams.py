# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""The team of every Slurm account, as a Prometheus series the metering push carries.

The Vantage usage breakdown attributes a standalone Slurm cluster's allocation to teams by their
Keycloak id, the identity the console and a Kubernetes namespace's ``vantage.io/team-id`` label
use. slurmctld only knows the account: a team's account is named after the team's LDAP group,
which is the team's name. This tick already lists the cluster's teams (id and name), so it
writes one recording rule per team::

    vantage_slurm_account_team_info{account="<team name>", team_id="<team uuid>"} 1

and asks Prometheus to reload when the set changed. The series goes out with the metering
``remote_write`` (it is in ``METERED_METRICS``), and the metering collector joins the
``slurm_account_jobs_*`` series to it on ``account``.

An account named apart from its team (``slurmAccountName``) matches no rule; its usage then
feeds no team, and its users still appear per user.
"""

from __future__ import annotations

import json
import logging
import os
import urllib.request
from collections.abc import Iterable
from pathlib import Path

from grafana_teams.vantage_api import Team

logger = logging.getLogger(__name__)

SERIES = "vantage_slurm_account_team_info"
GROUP = "vantage-slurm-account-teams"


def rules(teams: Iterable[Team]) -> str:
    """The rule file, sorted by account so an unchanged set renders the same bytes.

    Written as JSON, which is YAML, so no YAML library is needed here. A name the LDAP group
    would not keep as is (empty once trimmed) is skipped.
    """
    by_account: dict[str, str] = {}
    for team in teams:
        account = team.name.strip()
        if account and team.id:
            by_account[account] = team.id
    # The pair rides the rule's own labels, not the expression: no PromQL quoting to get right,
    # and promtool tells the rules apart (it compares a rule's name and labels).
    entries = [
        {"record": SERIES, "expr": "vector(1)", "labels": {"account": account, "team_id": team_id}}
        for account, team_id in sorted(by_account.items())
    ]
    return json.dumps({"groups": [{"name": GROUP, "rules": entries}]}, indent=2) + "\n"


def write_rules(path: Path, teams: Iterable[Team], reload_url: str | None) -> bool:
    """Write the rule file when it changed and reload Prometheus; return True if it changed.

    The file is 0644: Prometheus runs as its own user and only reads it. A failed reload is
    logged, not raised: Prometheus reads the file at its next start or reload anyway, and the
    Grafana sync this tick also runs must not stop over it.
    """
    content = rules(teams)
    if path.exists() and path.read_text() == content:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(content)
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)
    if reload_url:
        try:
            urllib.request.urlopen(urllib.request.Request(reload_url, method="POST"), timeout=10)
        except OSError as err:
            logger.warning("account teams: Prometheus reload failed (%s); it applies at its next reload", err)
    return True
