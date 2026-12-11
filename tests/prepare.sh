#!/bin/bash
# Make a bare Ubuntu 26.04 VM look like the Vantage image as far as the module
# can tell, and start the stub CDN. Test use only. Run as root on the VM, with
# stub_cdn.py next to this file:
#   scp tests/stub_cdn.py tests/prepare.sh user@vm: && ssh user@vm 'sudo bash prepare.sh'
set -euo pipefail

id -u slurm >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin slurm
install -d -m 0755 /etc/slurm
install -m 0600 -o slurm -g slurm <(echo "not a real key") /etc/slurm/jwt_hs256.key
install -m 0755 <(printf '#!/bin/sh\nexit 0\n') /usr/bin/scontrol

# What a release that minted a token for vref-agent left behind. The module has
# to remove all of it.
install -m 0750 <(printf '#!/bin/sh\nexit 0\n') /usr/local/sbin/vref-agent-slurm-token
printf '[Service]\nType=oneshot\nExecStart=/usr/local/sbin/vref-agent-slurm-token\n' >/etc/systemd/system/vref-agent-slurm-token.service
printf '[Timer]\nOnCalendar=daily\n[Install]\nWantedBy=timers.target\n' >/etc/systemd/system/vref-agent-slurm-token.timer
install -d -m 0750 /etc/vantage/vref-agent
install -m 0640 <(echo "old.minted.token") /etc/vantage/vref-agent/slurm.token
systemctl daemon-reload
systemctl enable --now vref-agent-slurm-token.timer

# A stand-in for the bundle of a cluster whose Slurm TLS has its own authority.
install -m 0644 <(printf -- '-----BEGIN CERTIFICATE-----\nnot a real certificate\n-----END CERTIFICATE-----\n') /etc/slurm/tls-ca.crt

# What the node looked like before the module, for verify_uninstall.sh to
# compare with after terraform destroy.
install -d -m 0700 /root/vantage-agents-before
cp -p /etc/nsswitch.conf /root/vantage-agents-before/nsswitch.conf
dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}' | sort >/root/vantage-agents-before/packages
if grep -qs pam_mkhomedir /etc/pam.d/common-session; then echo enabled; else echo disabled; fi >/root/vantage-agents-before/mkhomedir

install -m 0755 "$(dirname "$0")/stub_cdn.py" /usr/local/bin/stub_cdn.py
cat >/etc/systemd/system/stub-cdn.service <<'UNIT'
[Unit]
Description=Stub Vantage artifact CDN
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/stub_cdn.py 8099
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now stub-cdn.service
