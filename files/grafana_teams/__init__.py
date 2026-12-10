# Copyright 2026 Vantage Compute Corporation
# Licensed under the Apache License, Version 2.0 (see LICENSE).
"""Mirror the Vantage teams of this cluster into Grafana teams, folders and folder grants.

The same reconciler vdeployer runs beside Grafana on every Kubernetes cluster
(``vdeployer_web.reconcilers.grafana_teams``), ported to the machine charm. Grafana's Team Sync
would do this from the token's group claim, but it is an Enterprise feature and this Grafana is
OSS; the Teams API is not Enterprise, so the sync is reimplemented here.

Each tick:

* reads the teams this cluster belongs to from vantage-api (``teamsByCluster``, as the
  cluster's own Keycloak client, the one in the shared ``vantage-secret``);
* gives each team a Grafana team of the same name and puts its members in it, removing who
  left (a member who never opened Grafana has no user yet and is added on a later tick);
* gives each team a folder whose uid is the team's id and whose title is its name, editable by
  that team only: Grafana's default ``Viewer: View`` / ``Editor: Edit`` grants come off, or the
  whole org would read every team's folder;
* removes the Grafana team and the (empty) folder of a team this cluster has left, after it was
  absent on several complete ticks in a row.

The folder uid and title are the ones vantage-ui addresses a team's dashboards by
(``grafanaTeamFolderUid``), so the console can find them. Writing dashboards into those folders
is a separate step.

Standard library only: it runs from ``/opt`` with the system ``python3``, not the charm's venv.
"""
