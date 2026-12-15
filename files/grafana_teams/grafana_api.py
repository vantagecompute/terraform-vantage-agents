# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""The Grafana HTTP API calls the reconciler makes.

Mirrors ``vdeployer_web.reconcilers.grafana_teams.grafana_api``: same endpoints, same rules
(paged team listing, exact user match, folder ACL replaced not merged, service-account token
minted once and stored). Synchronous: one tick touches a handful of teams.
"""

from __future__ import annotations

import logging
import re
import secrets
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any

from grafana_teams.http import CredentialRejected, Http, HttpError

logger = logging.getLogger(__name__)

#: The reconciler's own Grafana service account, org Admin: teams, folder permissions and the
#: org's user list all need it. Same name as on Kubernetes clusters.
SERVICE_ACCOUNT_NAME = "vantage-team-sync"
SERVICE_ACCOUNT_ROLE = "Admin"

#: Grafana's folder permission levels, as the integers its API takes.
FOLDER_PERMISSION_VIEW = 1
FOLDER_PERMISSION_EDIT = 2
FOLDER_PERMISSION_ADMIN = 4

#: What a Grafana uid may hold: at most 40 of these characters.
_GRAFANA_UID = re.compile(r"[A-Za-z0-9_-]{1,40}")


def folder_uid_for_team(team_id: str) -> str:
    """The uid of a Vantage team's folder: the team's own id (a UUID, already a legal uid).

    The same uid vantage-ui addresses the folder by (``grafanaTeamFolderUid``).

    Raises:
        ValueError: ``team_id`` is not a legal Grafana uid.
    """
    if not _GRAFANA_UID.fullmatch(team_id):
        raise ValueError(f"team id {team_id!r} is not a legal Grafana folder uid")
    return team_id


@dataclass(frozen=True)
class GrafanaTeam:
    """One row from ``GET /api/teams/search``."""

    team_id: int
    name: str


class GrafanaClient:
    """Grafana's API, as a service account (bearer token) or the admin (basic auth)."""

    def __init__(self, http: Http) -> None:
        self._http = http

    # -- teams ------------------------------------------------------------------------------

    def list_teams(self) -> list[GrafanaTeam]:
        """Every team, paged to exhaustion (``perpage`` is capped server-side)."""
        teams: list[GrafanaTeam] = []
        page = 1
        while True:
            _, body = self._http.request("GET", "/api/teams/search", params={"perpage": 100, "page": page})
            rows = (body or {}).get("teams") or []
            teams.extend(GrafanaTeam(team_id=int(row["id"]), name=row["name"]) for row in rows)
            if not rows or len(teams) >= int((body or {}).get("totalCount") or 0):
                return teams
            page += 1

    def create_team(self, name: str) -> int:
        _, body = self._http.request("POST", "/api/teams", json_body={"name": name})
        return int(body["teamId"])

    def delete_team(self, team_id: int) -> None:
        """A team already gone is not an error."""
        self._http.request("DELETE", f"/api/teams/{team_id}", allow=(404,))

    def team_member_ids(self, team_id: int) -> set[int]:
        _, body = self._http.request("GET", f"/api/teams/{team_id}/members")
        return {int(row["userId"]) for row in body or []}

    def add_team_member(self, team_id: int, user_id: int) -> None:
        self._http.request("POST", f"/api/teams/{team_id}/members", json_body={"userId": user_id})

    def remove_team_member(self, team_id: int, user_id: int) -> None:
        self._http.request("DELETE", f"/api/teams/{team_id}/members/{user_id}")

    # -- users ------------------------------------------------------------------------------

    def find_user_id(self, login_or_email: str) -> int | None:
        """The Grafana user id for a login or email, or None if that person never signed in.

        ``/api/org/users`` (org-scoped, works for the service account) rather than the
        server-admin ``/api/users/lookup``. Its ``query`` is a substring search, so the exact
        match is made here: on a realm with ``alice`` and ``alice2``, the first row could be
        the wrong person.
        """
        status, body = self._http.request(
            "GET", "/api/org/users", params={"query": login_or_email, "perpage": 100}, allow=(404,)
        )
        if status == 404:
            return None
        for row in body or []:
            if login_or_email in (row.get("login"), row.get("email")):
                user_id = row.get("userId")
                return int(user_id) if user_id is not None else None
        return None

    # -- folders ----------------------------------------------------------------------------

    def find_folder(self, uid: str) -> dict[str, Any] | None:
        status, body = self._http.request("GET", f"/api/folders/{uid}", allow=(404,))
        return None if status == 404 else body

    def create_folder(self, uid: str, title: str, *, parent_uid: str | None = None) -> None:
        """Create a folder, nested under ``parent_uid`` when given (Grafana's nested folders)."""
        body: dict[str, Any] = {"uid": uid, "title": title}
        if parent_uid:
            body["parentUid"] = parent_uid
        self._http.request("POST", "/api/folders", json_body=body)

    def move_folder(self, uid: str, parent_uid: str) -> None:
        self._http.request("POST", f"/api/folders/{uid}/move", json_body={"parentUid": parent_uid})

    def child_folders(self, uid: str) -> list[dict[str, Any]]:
        """The folders directly inside folder ``uid``."""
        _, body = self._http.request("GET", "/api/folders", params={"parentUid": uid, "limit": 1000})
        return body or []

    def folder_dashboards(self, uid: str) -> list[dict[str, Any]]:
        """The dashboards directly inside folder ``uid``, with their tags."""
        _, body = self._http.request(
            "GET", "/api/search", params={"folderUIDs": uid, "type": "dash-db", "limit": 5000}
        )
        return body or []

    def update_folder_title(self, uid: str, title: str) -> None:
        self._http.request("PUT", f"/api/folders/{uid}", json_body={"title": title, "overwrite": True})

    def list_folders(self) -> list[dict[str, Any]]:
        """Top-level folders (``GET /api/folders`` without ``parentUid``), paged."""
        folders: list[dict[str, Any]] = []
        page = 1
        while True:
            _, body = self._http.request("GET", "/api/folders", params={"limit": 1000, "page": page})
            rows = body or []
            folders.extend(rows)
            if len(rows) < 1000:
                return folders
            page += 1

    def folder_has_contents(self, uid: str) -> bool:
        """Whether anything (dashboard, folder or library panel) sits directly in folder ``uid``.

        Search lists dashboards and folders only. Grafana deletes a folder's unused library panels
        with it, so they count too. Alert rules make Grafana refuse the delete instead (see
        :meth:`try_delete_folder`).
        """
        _, body = self._http.request("GET", "/api/search", params={"folderUIDs": uid, "limit": 1})
        if body:
            return True
        _, body = self._http.request(
            "GET", "/api/library-elements", params={"folderFilterUIDs": uid, "perPage": 1}
        )
        return bool(((body or {}).get("result") or {}).get("totalCount"))

    def delete_folder(self, uid: str) -> None:
        self._http.request("DELETE", f"/api/folders/{uid}", allow=(404,))

    def try_delete_folder(self, uid: str) -> bool:
        """Delete folder ``uid`` if Grafana lets us; False (logged) if it refuses.

        Grafana refuses a folder holding alert rules (this never forces it); a refusal keeps the
        folder rather than failing the whole pass, and the next pass tries again.
        """
        try:
            self.delete_folder(uid)
        except CredentialRejected:
            raise
        except HttpError as err:
            logger.warning("grafana_teams: folder %s kept: Grafana refused to delete it: %s", uid, err)
            return False
        return True

    # -- dashboards -------------------------------------------------------------------------

    def dashboards_by_tag(self, tag: str) -> list[dict[str, Any]]:
        """Every dashboard carrying ``tag``: ``uid``, ``folderUid`` and ``tags`` per row."""
        _, body = self._http.request("GET", "/api/search", params={"type": "dash-db", "tag": tag, "limit": 5000})
        return body or []

    def upsert_dashboard(self, dashboard: dict[str, Any], *, folder_uid: str) -> None:
        """Create or replace a dashboard by its uid, in ``folder_uid`` (moving it there if needed).

        ``id`` is cleared so Grafana matches on the uid alone, and ``overwrite`` replaces a copy a
        user edited: the published board is the source of truth, as on Kubernetes.
        """
        self._http.request(
            "POST",
            "/api/dashboards/db",
            json_body={
                "dashboard": {**dashboard, "id": None},
                "folderUid": folder_uid,
                "overwrite": True,
                "message": "vantage: published by the Grafana teams sync",
            },
        )

    def dashboard_exists(self, uid: str) -> bool:
        status, _ = self._http.request("GET", f"/api/dashboards/uid/{uid}", allow=(404,))
        return status != 404

    def delete_dashboard(self, uid: str) -> None:
        self._http.request("DELETE", f"/api/dashboards/uid/{uid}", allow=(404,))

    def datasource_exists(self, uid: str) -> bool:
        status, _ = self._http.request("GET", f"/api/datasources/uid/{uid}", allow=(404,))
        return status != 404

    def folder_permissions(self, uid: str) -> list[dict[str, Any]]:
        _, body = self._http.request("GET", f"/api/folders/{uid}/permissions")
        return body or []

    def set_folder_permissions(self, uid: str, items: list[dict[str, Any]]) -> None:
        """Replace a folder's permission list (Grafana drops every item not sent)."""
        self._http.request("POST", f"/api/folders/{uid}/permissions", json_body={"items": items})

    # -- service account (admin credential only) ---------------------------------------------

    def mint_service_account_token(self) -> str:
        """Create (or find) the reconciler's service account and return a new token.

        The one call that needs the admin credential. Idempotent by lookup: Grafana rejects a
        duplicate account name, so the account is found by name when it exists, and a fresh
        token is issued (a token's secret is shown once, at creation). Every other token on the
        account is revoked afterwards, so a rotation retires the credential it replaces.
        """
        account_id = self._create_service_account()
        if account_id is None:
            account_id = self._find_service_account_id()
        if account_id is None:
            raise RuntimeError(f"Grafana neither created nor lists service account {SERVICE_ACCOUNT_NAME!r}")
        issued = datetime.now(UTC).strftime("%Y%m%d%H%M%S")
        # Token names are unique per organisation; the random tail keeps two quick rotations apart.
        _, body = self._http.request(
            "POST",
            f"/api/serviceaccounts/{account_id}/tokens",
            json_body={"name": f"{SERVICE_ACCOUNT_NAME}-{issued}-{secrets.token_hex(4)}"},
        )
        key = (body or {}).get("key")
        if not key:
            raise RuntimeError("Grafana returned a service-account token with no key")
        self._revoke_other_tokens(account_id, keep_token_id=(body or {}).get("id"))
        logger.info("grafana_teams: minted a token for service account %s (id=%s)", SERVICE_ACCOUNT_NAME, account_id)
        return str(key)

    def _create_service_account(self) -> int | None:
        status, body = self._http.request(
            "POST",
            "/api/serviceaccounts",
            json_body={"name": SERVICE_ACCOUNT_NAME, "role": SERVICE_ACCOUNT_ROLE, "isDisabled": False},
            allow=(400, 409),
        )
        if status in (400, 409):
            return None
        account_id = (body or {}).get("id")
        return int(account_id) if account_id is not None else None

    def _find_service_account_id(self) -> int | None:
        _, body = self._http.request(
            "GET", "/api/serviceaccounts/search", params={"query": SERVICE_ACCOUNT_NAME, "perpage": 100}
        )
        for row in (body or {}).get("serviceAccounts") or []:
            if row.get("name") == SERVICE_ACCOUNT_NAME:
                return int(row["id"]) if row.get("id") is not None else None
        return None

    def _revoke_other_tokens(self, account_id: int, *, keep_token_id: Any) -> None:
        """Best effort: the new token is already in hand and Grafana never shows it again."""
        try:
            _, rows = self._http.request("GET", f"/api/serviceaccounts/{account_id}/tokens")
            for row in rows or []:
                if row.get("id") != keep_token_id:
                    self._http.request("DELETE", f"/api/serviceaccounts/{account_id}/tokens/{row['id']}")
        except (HttpError, KeyError) as err:
            logger.warning("grafana_teams: could not revoke superseded tokens: %s", err)


__all__ = [
    "FOLDER_PERMISSION_ADMIN",
    "FOLDER_PERMISSION_EDIT",
    "FOLDER_PERMISSION_VIEW",
    "CredentialRejected",
    "GrafanaClient",
    "GrafanaTeam",
    "SERVICE_ACCOUNT_NAME",
    "folder_uid_for_team",
]
