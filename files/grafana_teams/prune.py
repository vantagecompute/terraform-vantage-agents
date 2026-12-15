# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""Remove the Grafana team and folder of a Vantage team this cluster has left.

The teams pass only builds toward the teams vantage-api lists, so a team deleted in Vantage, or
removed from this cluster, would keep its Grafana team and folder. This is the half that takes
them down, with the same safeguards as vdeployer's ``prune``:

* What counts as ours: a top-level folder whose uid is a Vantage team id (a UUID) and whose ACL
  grants a Grafana team named exactly like the folder. The teams pass makes that and nothing
  else does. A Grafana team is only removed as the grantee of such a folder, never by name.
* When: only after the folder was absent from ``teamsByCluster`` on
  :data:`ABSENCE_CONFIRMATIONS_REQUIRED` consecutive complete ticks. A tick whose team list
  could not be read never gets here, and an empty list is not acted on at all, since that
  answer would take every folder down. The counts are kept in a state file, so a restart does
  not reset them.
* What goes: first the Slurm dashboards the sync published there (``slurm/<cluster>``, see
  :mod:`grafana_teams.slurm_dashboards`), then the folder if it is empty, then the Grafana team.
  A folder still holding something (a dashboard a member saved by hand, even inside the
  ``slurm`` subfolders) is kept and logged; with its team gone it is reachable by administrators
  only, and can be moved or deleted on purpose.
"""

from __future__ import annotations

import json
import logging
import re
from dataclasses import dataclass
from pathlib import Path

from grafana_teams.grafana_api import GrafanaClient
from grafana_teams.slurm_dashboards import MANAGED_TAG, SLURM_LEVEL, nested_folder_uid
from grafana_teams.vantage_api import Team

logger = logging.getLogger(__name__)

#: Consecutive complete ticks a team folder must be absent before it is removed.
ABSENCE_CONFIRMATIONS_REQUIRED = 3

_TEAM_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")


class AbsenceTracker:
    """Consecutive absent-tick counts per team folder uid, persisted to a JSON file."""

    def __init__(self, path: Path) -> None:
        self._path = path
        try:
            raw = json.loads(path.read_text())
            self.counts = {str(k): int(v) for k, v in raw.items()}
        except (OSError, ValueError, AttributeError):
            self.counts = {}

    def observe(self, absent: set[str]) -> dict[str, int]:
        """Record one tick's absent folders; a folder that reappears is forgotten."""
        self.counts = {uid: self.counts.get(uid, 0) + 1 for uid in absent}
        self._path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self._path.with_name(f".{self._path.name}.tmp")
        tmp.write_text(json.dumps(self.counts, sort_keys=True))
        tmp.replace(self._path)
        return dict(self.counts)


@dataclass(frozen=True)
class PruneResult:
    teams_removed: int = 0
    folders_removed: int = 0
    folders_kept: int = 0


def _orphans(grafana: GrafanaClient, teams: list[Team]) -> dict[str, tuple[str, int]]:
    """``{folder uid: (title, grafana team id)}`` for our team folders whose team is gone."""
    wanted = {team.id for team in teams}
    by_name = {team.name: team.team_id for team in grafana.list_teams()}
    out: dict[str, tuple[str, int]] = {}
    for folder in grafana.list_folders():
        uid = str(folder.get("uid") or "")
        title = str(folder.get("title") or "")
        if uid in wanted or not _TEAM_ID.fullmatch(uid):
            continue
        team_id = by_name.get(title)
        if team_id is None:
            continue
        grants = grafana.folder_permissions(uid)
        if any(item.get("teamId") == team_id for item in grants):
            out[uid] = (title, team_id)
    return out


def remove_managed_subfolders(grafana: GrafanaClient, team_folder_uid: str) -> int:
    """Delete the ``slurm`` subtree the sync made in a team folder, if it holds only its boards.

    Only folders whose uid the sync derives (``<team8>-slurm...``) are considered, deepest first,
    and one goes only when every dashboard in it carries the managed tag and no folder is left
    inside it: a board someone saved there by hand keeps its folder, and so its parents. Grafana
    deletes a folder's dashboards with it. Returns the number of folders removed.
    """
    prefix = nested_folder_uid(team_folder_uid, [SLURM_LEVEL])

    def walk(uid: str) -> bool:
        """Remove ``uid``'s managed subtree; True if ``uid`` itself was removed."""
        nonlocal removed
        children = [c for c in grafana.child_folders(uid) if str(c.get("uid", "")).startswith(prefix)]
        for child in children:
            walk(str(child["uid"]))
        if grafana.child_folders(uid):
            return False
        boards = grafana.folder_dashboards(uid)
        if any(MANAGED_TAG not in (b.get("tags") or []) for b in boards):
            logger.warning("grafana_teams: folder %s holds a dashboard the sync did not publish; kept", uid)
            return False
        if not grafana.try_delete_folder(uid):
            return False
        removed += 1
        logger.info("grafana_teams: removed folder %s and its %d published dashboard(s)", uid, len(boards))
        return True

    removed = 0
    for child in grafana.child_folders(team_folder_uid):
        if str(child.get("uid", "")) == prefix:
            walk(prefix)
    return removed


def prune_removed_teams(
    grafana: GrafanaClient,
    teams: list[Team],
    tracker: AbsenceTracker,
    *,
    confirmations_required: int = ABSENCE_CONFIRMATIONS_REQUIRED,
) -> PruneResult:
    """Remove what belongs to teams absent long enough; ``teams`` must be a complete answer."""
    if not teams:
        logger.warning("grafana_teams: vantage-api listed no team; nothing is pruned on this tick")
        return PruneResult()

    orphans = _orphans(grafana, teams)
    counts = tracker.observe(set(orphans))
    removed_teams = removed_folders = kept = 0
    for uid, (title, team_id) in sorted(orphans.items()):
        count = counts.get(uid, 0)
        if count < confirmations_required:
            logger.info("grafana_teams: team folder %s (%r) absent %d/%d ticks", uid, title, count, confirmations_required)
            continue
        removed_folders += remove_managed_subfolders(grafana, uid)
        if grafana.folder_has_contents(uid):
            kept += 1
            logger.warning(
                "grafana_teams: team %r left this cluster but its folder %s is not empty; kept for an admin to move or delete",
                title,
                uid,
            )
        elif grafana.try_delete_folder(uid):
            removed_folders += 1
            logger.info("grafana_teams: removed folder %s of team %r", uid, title)
        else:
            kept += 1
        grafana.delete_team(team_id)
        removed_teams += 1
        logger.info("grafana_teams: removed team %r (id=%s)", title, team_id)
    return PruneResult(teams_removed=removed_teams, folders_removed=removed_folders, folders_kept=kept)
