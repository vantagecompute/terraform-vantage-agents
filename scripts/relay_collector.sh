#!/bin/bash
# The job log collector on a compute node. Slurm 26.11's relay_io/uds_json
# plugin (slurmd and slurmstepd) sends every relayed job's output, one JSON
# record per datagram, to a UNIX socket that a local collector must own. This
# is that collector: Vector, bound to $RELAY_SOCKET, forwarding each record to
# the monitoring machine's receiver (basic auth), which writes it to Loki.
#
# Slurm sends only to a socket owned by root (or SlurmdUser) in a directory
# owned by root and writable by nobody else, so Vector runs as root, with no
# capabilities. Records wait in a disk buffer while the receiver is away.
# shellcheck disable=SC1091,SC2034 # CHANGED and RESTART_MARKER are read by lib.sh
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/relay-collector"
FILES="$STATE/files"
SYSCTL=/etc/sysctl.d/60-vantage-relay-io.conf

preflight_base
install -d -m 0700 -o root -g root "$STATE"
RESTART_MARKER="$STATE/collector.restart-pending"

# The kernel queues only net.unix.max_dgram_qlen datagrams per socket (10 by
# default): too few for a burst of job output. It must be raised before the
# collector binds.
qlen=$(sysctl -n net.unix.max_dgram_qlen)
if [ "$qlen" -lt 512 ]; then
  [ -f "$STATE/qlen.before" ] || echo "$qlen" >"$STATE/qlen.before"
  printf '# Managed by Terraform (module terraform-vantage-agents).\nnet.unix.max_dgram_qlen = 512\n' >"$HERE/sysctl.conf"
  unit_noted "$STATE" "$HERE/sysctl.conf" "$SYSCTL"
  sysctl -q -w net.unix.max_dgram_qlen=512
fi

install_vector "$FILES"
install -d -m 0700 -o root -g root /etc/vantage-relay-io /var/lib/vantage-relay-io
for p in /etc/vantage-relay-io /var/lib/vantage-relay-io; do
  grep -qxF "$p" "$FILES" 2>/dev/null || echo "$p" >>"$FILES"
done
install_file "$HERE/relay-collector.yaml" /etc/vantage-relay-io/vector.yaml 0600 root root

dir=$(dirname "$RELAY_SOCKET")
cat >"$HERE/collector.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Collect Slurm job output (relay_io) for the monitoring machine
After=network-online.target
Wants=network-online.target
# Before slurmd, so the socket is there for the first job after a boot.
Before=slurmd.service

[Service]
User=root
Group=root
Environment=VECTOR_DATA_DIR=/var/lib/vantage-relay-io
RuntimeDirectory=$(basename "$dir")
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=no
# Vector does not remove a socket left by a crash, and then cannot bind.
ExecStartPre=/bin/rm -f $RELAY_SOCKET
ExecStartPre=/opt/vector/bin/vector validate --no-environment --config-yaml /etc/vantage-relay-io/vector.yaml
ExecStart=/opt/vector/bin/vector --config-yaml /etc/vantage-relay-io/vector.yaml
Restart=always
RestartSec=5
CapabilityBoundingSet=
AmbientCapabilities=
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/vantage-relay-io
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
unit_noted "$STATE" "$HERE/collector.service" /etc/systemd/system/vantage-relay-io.service
systemctl daemon-reload
start_service vantage-relay-io.service
[ -S "$RELAY_SOCKET" ] || die "the collector runs but $RELAY_SOCKET is not a socket: journalctl -u vantage-relay-io"
say "job output relayed by Slurm on this node goes to the monitoring machine ($RELAY_SOCKET)"
