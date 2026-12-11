# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""Converge Grafana's teams, memberships and team folders onto this cluster's Vantage teams.

Ported from ``vdeployer_web.reconcilers.grafana_teams`` (``reconcile_teams`` and its folder
helpers), with the same rules, so a team reads the same in Grafana on either kind of cluster.
Idempotent: desired state is compared against actual and only the difference is written.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Any

from grafana_teams.grafana_api import FOLDER_PERMISSION_EDIT, GrafanaClient, folder_uid_for_team
from grafana_teams.vantage_api import Team

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class TickResult:
    """What one pass changed (and how many members could not be placed yet)."""

    teams_created: int = 0
    members_added: int = 0
    members_removed: int = 0
    members_unknown: int = 0
    folders_created: int = 0
    folder_grants: int = 0


def desired_identities(team: Team) -> list[str]:
    """The identities to look each member up by.

    ``username`` is Keycloak's ``preferred_username``, which is what Grafana stores as the login
    when ``auth.jwt`` auto-creates the user (``GF_AUTH_JWT_USERNAME_CLAIM=preferred_username``).
    Email is the fallback for a member without one; not the other way round, since two
    accounts can share a mailbox.
    """
    out: list[str] = []
    for member in team.members:
        if member.username:
            out.append(member.username)
        elif member.email:
            out.append(member.email)
    return out


def settable_permissions(current: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """``current`` reduced to what a POST may carry: no inherited items, only the two keys."""
    items: list[dict[str, Any]] = []
    for item in current:
        if item.get("inherited"):
            continue
        if item.get("userId"):
            items.append({"userId": item["userId"], "permission": item["permission"]})
        elif item.get("teamId"):
            items.append({"teamId": item["teamId"], "permission": item["permission"]})
        elif item.get("role"):
            items.append({"role": item["role"], "permission": item["permission"]})
    return items


def desired_permissions(current: list[dict[str, Any]], *, team_id: int, permission: int) -> list[dict[str, Any]]:
    """The ACL a team folder should carry, given what it carries now.

    The team's own item is replaced at ``permission``. Every built-in role item comes off:
    Grafana stamps ``Viewer: View`` and ``Editor: Edit`` on each folder it creates, and every
    signed-in user holds one of those roles, so left in place they give each team's folder to
    the whole org. User items stay (the creating service account holds Admin), and so do other
    teams' items: this owns its own grant, not the folder's whole guest list.
    """
    items = [
        item
        for item in settable_permissions(current)
        if not item.get("role") and item.get("teamId") != team_id
    ]
    items.append({"teamId": team_id, "permission": permission})
    return items


def acl_key(item: dict[str, Any]) -> tuple[str, Any, Any]:
    """An order-independent identity for a permission item (Grafana's order is not stable)."""
    if item.get("userId"):
        return ("user", item["userId"], item["permission"])
    if item.get("teamId"):
        return ("team", item["teamId"], item["permission"])
    return ("role", item.get("role"), item["permission"])


def ensure_team_folder(
    grafana: GrafanaClient, team: Team, grafana_team_id: int, *, permission: int
) -> tuple[bool, bool]:
    """Give a team a folder only it can edit; return ``(created, permissions_written)``.

    Uid is the team's id, title its name, so a rename retitles the folder instead of orphaning
    it. The ACL write is read-modify-write, because the endpoint replaces the list, and is
    compared on the whole ACL, not on the presence of this team's item: the narrower check is
    what once let the org-wide role grants survive on folders that already had the team.
    """
    uid = folder_uid_for_team(team.id)
    created = False
    folder = grafana.find_folder(uid)
    if folder is None:
        grafana.create_folder(uid, team.name)
        created = True
        logger.info("grafana_teams: created folder uid=%s for team=%s", uid, team.name)
    elif folder.get("title") != team.name:
        grafana.update_folder_title(uid, team.name)
        logger.info("grafana_teams: retitled folder uid=%s to %r", uid, team.name)

    current = grafana.folder_permissions(uid)
    desired = desired_permissions(current, team_id=grafana_team_id, permission=permission)
    if {acl_key(i) for i in desired} == {acl_key(i) for i in settable_permissions(current)}:
        return created, False
    grafana.set_folder_permissions(uid, desired)
    logger.info("grafana_teams: folder %s now editable by team %s only", uid, team.name)
    return created, True


def reconcile_teams(
    grafana: GrafanaClient,
    teams: list[Team],
    *,
    prune_members: bool = True,
    folder_permission: int = FOLDER_PERMISSION_EDIT,
) -> TickResult:
    """Converge Grafana onto ``teams`` (every team this cluster belongs to).

    Only teams named by ``teams`` are touched: a Grafana team made by hand, or by anything
    else, is left alone. Removed members are pruned by default, since a stale membership
    outliving someone's removal from the team is the failure this sync exists to close.
    """
    existing = {team.name: team.team_id for team in grafana.list_teams()}
    created = added = removed = unknown = folders_created = folder_grants = 0

    for team in teams:
        team_id = existing.get(team.name)
        if team_id is None:
            team_id = grafana.create_team(team.name)
            created += 1
            logger.info("grafana_teams: created team %s (id=%s)", team.name, team_id)

        desired_ids: set[int] = set()
        for identity in desired_identities(team):
            user_id = grafana.find_user_id(identity)
            if user_id is None:
                unknown += 1
                logger.info("grafana_teams: no Grafana user for %s yet (never signed in); team=%s", identity, team.name)
                continue
            desired_ids.add(user_id)

        made, granted = ensure_team_folder(grafana, team, team_id, permission=folder_permission)
        folders_created += int(made)
        folder_grants += int(granted)

        current_ids = grafana.team_member_ids(team_id)
        for user_id in sorted(desired_ids - current_ids):
            grafana.add_team_member(team_id, user_id)
            added += 1
        if prune_members:
            for user_id in sorted(current_ids - desired_ids):
                grafana.remove_team_member(team_id, user_id)
                removed += 1

    return TickResult(
        teams_created=created,
        members_added=added,
        members_removed=removed,
        members_unknown=unknown,
        folders_created=folders_created,
        folder_grants=folder_grants,
    )
