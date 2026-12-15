# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""One reconcile tick: ``python3 -m grafana_teams``, run by ``vantage-grafana-teams.timer``.

Configuration comes from the environment, which the charm writes to
``/etc/vantage/grafana-teams/env`` (0600). Grafana is reached on the unit's bind address, the
address it listens on; nothing leaves the machine but the vantage-api and Keycloak calls.

Grafana credential. The reconciler runs as a Grafana service account (org Admin), not as the
admin user: the admin password is read only to mint that account's token, which is then kept in
``<state dir>/token`` (0600) and used from then on. Deleting the file rotates it (the next tick
mints a new one and revokes the old); a token Grafana rejects is replaced the same way, once
per tick.

Every tick writes ``<state dir>/last-result.json`` for the charm's status, and exits non-zero
on failure so ``systemctl status`` and the journal show it.
"""

from __future__ import annotations

import json
import logging
import os
import subprocess
import sys
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from pathlib import Path

from grafana_teams import account_teams, standalone
from grafana_teams.grafana_api import GrafanaClient
from grafana_teams.http import CredentialRejected, Http, HttpError
from grafana_teams.prune import AbsenceTracker, prune_removed_teams
from grafana_teams.reconcile import reconcile_teams
from grafana_teams.slurm_dashboards import publish_slurm_dashboards, restrict_admin_folder
from grafana_teams.vantage_api import TeamsUnavailable, client_token, fetch_teams

logger = logging.getLogger("grafana_teams")

ADMIN_USER = "admin"


@dataclass(frozen=True)
class Config:
    grafana_url: str
    token_url: str
    graphql_url: str
    client_id: str
    client_secret: str
    admin_password_file: Path
    state_dir: Path
    # Where the Slurm account -> team rules go, and Prometheus' reload endpoint. Unset, no rules.
    prom_rules_file: Path | None = None
    prom_reload_url: str | None = None
    # The team whose folder holds the Slurm boards (grafana-owner-team). Unset, it is inferred.
    owner_team: str = ""
    mode: str = "off"

    @classmethod
    def from_env(cls, env: dict[str, str]) -> Config:
        """Read ``GRAFANA_TEAMS_*``; a missing value raises ``KeyError`` naming it."""
        return cls(
            mode=env.get("GRAFANA_TEAMS_RECONCILER_MODE", "off"),
            grafana_url=env["GRAFANA_TEAMS_GRAFANA_URL"],
            token_url=env["GRAFANA_TEAMS_TOKEN_URL"],
            graphql_url=env["GRAFANA_TEAMS_GRAPHQL_URL"],
            client_id=env["GRAFANA_TEAMS_CLIENT_ID"],
            client_secret=env["GRAFANA_TEAMS_CLIENT_SECRET"],
            admin_password_file=Path(env["GRAFANA_TEAMS_ADMIN_PASSWORD_FILE"]),
            state_dir=Path(env.get("GRAFANA_TEAMS_STATE_DIR") or "/var/lib/vantage-grafana-teams"),
            prom_rules_file=Path(env["GRAFANA_TEAMS_PROM_RULES_FILE"]) if env.get("GRAFANA_TEAMS_PROM_RULES_FILE") else None,
            prom_reload_url=env.get("GRAFANA_TEAMS_PROM_RELOAD_URL") or None,
            owner_team=env.get("GRAFANA_TEAMS_OWNER_TEAM", ""),
        )


def _write_private(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(content)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def _mint_token(cfg: Config) -> str:
    password = cfg.admin_password_file.read_text().strip()
    admin = GrafanaClient(Http(cfg.grafana_url, basic=(ADMIN_USER, password)))
    token = admin.mint_service_account_token()
    _write_private(cfg.state_dir / "token", token)
    return token


def _service_account_token(cfg: Config) -> str:
    path = cfg.state_dir / "token"
    if path.exists() and path.read_text().strip():
        return path.read_text().strip()
    return _mint_token(cfg)


def tick(cfg: Config) -> dict:
    """One pass. Returns the summary written to last-result.json; raises on failure."""
    vantage_token = client_token(cfg.token_url, cfg.client_id, cfg.client_secret)
    teams = fetch_teams(cfg.graphql_url, vantage_token, cfg.client_id)
    # Before Grafana: the metering breakdown needs the account -> team map even while Grafana is down.
    rules_changed = False
    if cfg.prom_rules_file:
        rules_changed = account_teams.write_rules(cfg.prom_rules_file, teams, cfg.prom_reload_url)

    if cfg.mode not in ("plan", "apply", "off"):
        raise ValueError("unknown Grafana reconciler mode")
    token = _service_account_token(cfg)
    if cfg.mode == "apply":
        try:
            count = standalone.publish(cfg, GrafanaClient(Http(cfg.grafana_url, bearer=token)), teams)
        except CredentialRejected:
            count = standalone.publish(cfg, GrafanaClient(Http(cfg.grafana_url, bearer=_mint_token(cfg))), teams)
        return {"exported": count, "account_team_rules_changed": rules_changed}

    try:
        grafana = GrafanaClient(Http(cfg.grafana_url, bearer=token))
        result = reconcile_teams(grafana, teams)
    except CredentialRejected:
        logger.warning("grafana_teams: Grafana rejected the stored token; minting a new one")
        grafana = GrafanaClient(Http(cfg.grafana_url, bearer=_mint_token(cfg)))
        result = reconcile_teams(grafana, teams)

    dashboards = publish_slurm_dashboards(grafana, teams, cfg.client_id, cfg.owner_team)
    restrict_admin_folder(grafana)
    pruned = prune_removed_teams(grafana, teams, AbsenceTracker(cfg.state_dir / "absent.json"))
    if cfg.mode == "plan":
        standalone.publish(cfg, grafana, teams)
    return {
        "teams": len(teams),
        **asdict(result),
        **asdict(dashboards),
        **asdict(pruned),
        "account_team_rules_changed": rules_changed,
    }


def main(env: dict[str, str] | None = None) -> int:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    env = dict(os.environ if env is None else env)
    try:
        cfg = Config.from_env(env)
    except KeyError as missing:
        logger.error("grafana_teams: %s is not set; the charm writes it once vantage-secret is set", missing)
        return 2

    now = datetime.now(UTC).isoformat(timespec="seconds")
    try:
        summary = tick(cfg)
    except (subprocess.CalledProcessError, TeamsUnavailable, HttpError, OSError, RuntimeError, ValueError) as err:
        logger.error("grafana_teams: tick failed: %s", err)
        _write_private(cfg.state_dir / "last-result.json", json.dumps({"ok": False, "at": now, "error": str(err)}))
        return 1
    logger.info("grafana_teams: tick done: %s", summary)
    _write_private(cfg.state_dir / "last-result.json", json.dumps({"ok": True, "at": now, "summary": summary}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
