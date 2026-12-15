# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""Which Vantage teams this cluster belongs to, from vantage-api.

``teamsByCluster`` on ``https://apis.<env>/teams/graphql``, called with a client-credentials
token of the cluster's own Keycloak client. It returns only the teams the cluster's service
account is a member of (the teams the cluster was added to), so the cluster cannot enumerate
the organization. The same query vdeployer's reconcilers use.
"""

from __future__ import annotations

from dataclasses import dataclass, field

from grafana_teams.http import Http

TEAMS_QUERY = """
query ReconcilerTeams($clusterId: String!) {
  teamsByCluster(clusterId: $clusterId) {
    id
    name
    userAssociations {
      userId
      username
      email
    }
  }
}
""".strip()


@dataclass(frozen=True)
class Member:
    """A human member of a team (vantage-api filters service accounts out)."""

    username: str
    email: str | None = None


@dataclass(frozen=True)
class Team:
    """A Vantage team: its id (a UUID), its name and its members."""

    id: str
    name: str
    members: list[Member] = field(default_factory=list)


class TeamsUnavailable(Exception):
    """vantage-api did not give a usable answer; the tick must not act on an empty list."""


def client_token(token_url: str, client_id: str, client_secret: str, *, timeout: float = 30.0) -> str:
    """A client-credentials access token for the cluster's Keycloak client."""
    _, body = Http(token_url, timeout=timeout).request(
        "POST",
        "",
        form={"grant_type": "client_credentials", "client_id": client_id, "client_secret": client_secret},
    )
    token = (body or {}).get("access_token")
    if not token:
        raise TeamsUnavailable("Keycloak returned no access_token")
    return str(token)


def fetch_teams(graphql_url: str, token: str, cluster_id: str, *, timeout: float = 30.0) -> list[Team]:
    """The teams this cluster belongs to.

    Raises:
        TeamsUnavailable: on a GraphQL error, or when vantage-api finds no service account for
            the cluster (``null``): either way the answer says nothing about who left.
    """
    _, body = Http(graphql_url, bearer=token, timeout=timeout).request(
        "POST", "", json_body={"query": TEAMS_QUERY, "variables": {"clusterId": cluster_id}}
    )
    body = body or {}
    if body.get("errors"):
        raise TeamsUnavailable(f"teamsByCluster failed: {body['errors']}")
    rows = (body.get("data") or {}).get("teamsByCluster")
    if rows is None:
        raise TeamsUnavailable(f"vantage-api knows no service account for cluster {cluster_id!r}")
    teams = []
    for row in rows:
        members = [
            Member(username=str(assoc.get("username") or ""), email=assoc.get("email"))
            for assoc in row.get("userAssociations") or []
        ]
        teams.append(Team(id=str(row["id"]), name=str(row["name"]), members=members))
    return teams
