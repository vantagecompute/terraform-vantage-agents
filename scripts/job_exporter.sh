#!/bin/bash
# slurm-job-exporter on a compute node, as the vantage-slurm-job-exporter charm
# runs it: per-job CPU, memory and process counts from the job cgroups, on
# :9798. It needs Slurm's cgroup plugins (ProctrackType=proctrack/cgroup,
# TaskPlugin with task/cgroup), which is how Slurm 26.11 is usually set up.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/job-exporter"
DEST=/opt/slurm-job-exporter/slurm-job-exporter.py
UNIT=/etc/systemd/system/slurm-job-exporter.service

preflight_base
apt_install_noted "$STATE" python3-psutil python3-prometheus-client
grep -qxF /opt/slurm-job-exporter "$STATE/files" 2>/dev/null || echo /opt/slurm-job-exporter >>"$STATE/files"

cat >"$HERE/slurm-job-exporter.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Per-job Slurm metrics for Prometheus
After=network-online.target slurmd.service

[Service]
# Reads every job's cgroup and process table.
User=root
ExecStart=/usr/bin/python3 $DEST --port 9798 --monitor none
Restart=on-failure
RestartSec=10
KillMode=process

[Install]
WantedBy=multi-user.target
UNIT
unit_noted "$STATE" "$HERE/slurm-job-exporter.service" "$UNIT"
install_file "$HERE/slurm-job-exporter.py" "$DEST" 0755 root root
systemctl daemon-reload
start_service slurm-job-exporter.service
say "job exporter serves :9798"
