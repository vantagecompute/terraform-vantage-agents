#!/bin/bash
# prometheus-node-exporter from the Ubuntu archive, as the vantage-node-exporter
# charm installs it: host CPU, memory, disk and network on :9100, scraped by
# the monitoring machine's Prometheus.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/node-exporter"
preflight_base
apt_install_noted "$STATE" prometheus-node-exporter
claim_users "$STATE" prometheus
systemctl enable --now prometheus-node-exporter.service
sleep 1
systemctl is-active --quiet prometheus-node-exporter.service \
  || die "prometheus-node-exporter did not start: journalctl -u prometheus-node-exporter"
say "node exporter serves :9100"
