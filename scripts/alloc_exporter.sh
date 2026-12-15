#!/bin/bash
# The allocation exporter on a slurmctld machine, as the vantage-slurmctld charm
# runs it: CPUs and GPUs allocated per user, account and GPU use, from
# squeue --json, on :9799. Vantage's usage breakdown reads it through the
# metering. Runs as the Slurm user, which sees every job.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/alloc-exporter"
DIR=/opt/vantage-slurm-alloc-exporter
UNIT=/etc/systemd/system/vantage-slurm-alloc-exporter.service

preflight_base
getent passwd "$SLURM_USER" >/dev/null || die "the Slurm user $SLURM_USER does not exist on $(hostname)."
SQUEUE=$(slurm_command squeue)
[ -n "$SQUEUE" ] || die "squeue was not found on $(hostname); the allocation exporter reads jobs with it."
CONF=$(slurm_conf_of slurmctld.service)
ADDR=$(routable_address)
[ -n "$ADDR" ] || die "could not find this machine's routable address to serve the allocation exporter on."
case $ADDR in *:*) LISTEN="[$ADDR]:9799" ;; *) LISTEN="$ADDR:9799" ;; esac

install -d -m 0700 -o root -g root "$STATE"
grep -qxF "$DIR" "$STATE/files" 2>/dev/null || echo "$DIR" >>"$STATE/files"
install_file "$HERE/vantage_slurm_alloc_exporter.py" "$DIR/vantage_slurm_alloc_exporter.py" 0755 root root

cat >"$HERE/alloc.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Vantage Slurm allocation exporter (CPUs and GPUs per user and account)
After=network-online.target slurmctld.service
Wants=network-online.target

[Service]
Type=simple
User=$SLURM_USER
Group=$(id -gn "$SLURM_USER")
Environment=SLURM_CONF=$CONF
ExecStart=/usr/bin/python3 $DIR/vantage_slurm_alloc_exporter.py --listen $LISTEN --squeue $SQUEUE
Restart=on-failure
RestartSec=10s
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
unit_noted "$STATE" "$HERE/alloc.service" "$UNIT"
systemctl daemon-reload
start_service vantage-slurm-alloc-exporter.service
say "allocation exporter serves $LISTEN"
