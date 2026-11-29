#!/bin/bash
# Put the node back the way an earlier release of the module left it, running a
# vref-agent build that only reads a minted token. Test use only. Run as root on
# the VM, after the module has been applied once.
#
# The next apply is pinned to that same build, so nothing is reinstalled: the
# module has to refuse it and leave everything staged here as it is.
set -euo pipefail

curl -fsS -H "Authorization: Bearer stub-token" -o /tmp/old-vref-agent \
  http://127.0.0.1:8099/binaries/vref-agent/linux-amd64/0.1.4-tokenfile/vref-agent
install -m 0755 /tmp/old-vref-agent /usr/bin/vref-agent
rm -f /tmp/old-vref-agent

sed -i -e '/^VREF_AGENT_SLURM_TOKEN_KEY_FILE=/d' -e '/^VREF_AGENT_SLURM_USER=/d' /etc/vantage/vref-agent/env
echo 'VREF_AGENT_SLURM_TOKEN_FILE="/etc/vantage/vref-agent/slurm.token"' >>/etc/vantage/vref-agent/env
install -m 0640 -o root -g vref-agent <(echo "old.minted.token") /etc/vantage/vref-agent/slurm.token
# An agent that reads a token was never given the signing key.
rm -f /etc/vantage/vref-agent/jwt_hs256.key

install -m 0750 <(printf '#!/bin/sh\nexit 0\n') /usr/local/sbin/vref-agent-slurm-token
printf '[Service]\nType=oneshot\nExecStart=/usr/local/sbin/vref-agent-slurm-token\n' >/etc/systemd/system/vref-agent-slurm-token.service
printf '[Timer]\nOnCalendar=daily\n[Install]\nWantedBy=timers.target\n' >/etc/systemd/system/vref-agent-slurm-token.timer
systemctl daemon-reload
systemctl enable --now vref-agent-slurm-token.timer

sha256sum /etc/vantage/vref-agent/env /etc/vantage/vref-agent/slurm.token >/root/vref-agent-before.sha256
