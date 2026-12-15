"""Exercise the writer handoff with real dashboard templates."""

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "files"))
from grafana_teams import __main__ as entry, standalone
from grafana_teams.vantage_api import Team


class TestHandoff(unittest.TestCase):
    def setUp(self):
        self.team = Team(id="0c74b106-ff6a-4166-835a-9f65ac0d6e02", name="bar")
        self.grafana = Mock()
        self.grafana.datasource_exists.return_value = True

    def test_inventory(self):
        files = standalone.inventory(self.grafana, [self.team], "cluster", "BAR")
        entries = json.loads(files["inventory.yaml"])["dashboards"]
        self.assertEqual(len(entries), 9)
        self.assertEqual(entries[0]["folder"], ["slurm", "cluster"])
        self.assertEqual(entries[0]["teamID"], self.team.id)
        self.grafana.datasource_exists.return_value = False
        self.assertEqual(len(standalone.inventory(self.grafana, [self.team], "cluster", "")), 7)
        with self.assertRaises(ValueError):
            standalone.inventory(self.grafana, [self.team], "cluster", "wrong")

    def test_apply_and_rotation(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(standalone, "ROOT", Path(tmp)),
            patch.object(standalone.subprocess, "run") as run,
            patch.object(entry, "fetch_teams", return_value=[self.team]),
            patch.object(entry, "client_token"),
            patch.object(entry.account_teams, "write_rules") as rules,
            patch.object(entry, "GrafanaClient", return_value=self.grafana),
            patch.object(entry, "reconcile_teams") as writer,
        ):
            cfg = entry.Config(
                "url",
                "token",
                "graphql",
                "cluster",
                "secret",
                Path(tmp),
                Path(tmp),
                prom_rules_file=Path(tmp) / "rules",
                mode="apply",
            )
            token = Path(tmp) / "token"
            token.write_text("test")
            self.assertEqual(entry.tick(cfg)["exported"], 9)
            rules.assert_called_once()
            writer.assert_not_called()
            run.assert_any_call(["systemctl", "start", standalone.SERVICE], check=True)
            run.reset_mock()
            entry.tick(cfg)
            self.assertFalse(any("stop" in c.args[0] for c in run.mock_calls))
            token.write_text("rotated")
            entry.tick(cfg)
            run.assert_any_call(["systemctl", "stop", standalone.SERVICE], check=True)


if __name__ == "__main__":
    unittest.main()
