#!/bin/bash
# A real Slurm on a bare Ubuntu 26.04 VM, as a cluster looks before Vantage
# trusts it: slurmctld, slurmdbd (MariaDB) and slurmrestd from the Ubuntu
# archive, munge between the daemons, and auth/jwt with the local HS256 key
# only, so a Vantage (RS256) user token is refused. Plus the stub CDN, which
# also serves the realm keys. Test use only; run as root on the VM:
#   scp tests/stub_cdn.py tests/prepare_slurm.sh user@vm: && ssh user@vm 'sudo bash prepare_slurm.sh'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get -o DPkg::Lock::Timeout=600 update -qq
apt-get -o DPkg::Lock::Timeout=600 install -y -qq \
  slurmctld slurmdbd slurmrestd slurm-client slurm-wlm-jwt-plugin slurm-wlm-influxdb-plugin munge mariadb-server >/dev/null

host=$(hostname -s)
install -d -m 0755 -o slurm -g slurm /var/spool/slurmctld /var/log/slurm
[ -s /etc/slurm/jwt_hs256.key ] || install -m 0600 -o slurm -g slurm <(head -c 32 /dev/urandom | base64) /etc/slurm/jwt_hs256.key

cat >/etc/slurm/slurm.conf <<CONF
ClusterName=proof
SlurmctldHost=$host
AuthType=auth/munge
AuthAltTypes=auth/jwt
AuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key
SlurmUser=slurm
StateSaveLocation=/var/spool/slurmctld
SlurmctldLogFile=/var/log/slurm/slurmctld.log
AccountingStorageType=accounting_storage/slurmdbd
AccountingStorageHost=localhost
ProctrackType=proctrack/linuxproc
TaskPlugin=task/none
NodeName=$host CPUs=1 State=UNKNOWN
PartitionName=debug Nodes=ALL Default=YES State=UP
# Exercises the include walk.
Include slurm.conf.site
CONF
echo "# Site settings." >/etc/slurm/slurm.conf.site
chmod 0644 /etc/slurm/slurm.conf /etc/slurm/slurm.conf.site

cat >/etc/slurm/slurmdbd.conf <<CONF
AuthType=auth/munge
AuthAltTypes=auth/jwt
AuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key
DbdHost=localhost
SlurmUser=slurm
StorageType=accounting_storage/mysql
StorageHost=localhost
StorageUser=slurm
StoragePass=proof-only
StorageLoc=slurm_acct_db
LogFile=/var/log/slurm/slurmdbd.log
PidFile=/run/slurmdbd/slurmdbd.pid
CONF
chown slurm:slurm /etc/slurm/slurmdbd.conf
chmod 0600 /etc/slurm/slurmdbd.conf

systemctl enable --now mariadb munge
mysql -e "CREATE USER IF NOT EXISTS 'slurm'@'localhost' IDENTIFIED BY 'proof-only'; GRANT ALL ON slurm_acct_db.* TO 'slurm'@'localhost'; FLUSH PRIVILEGES;"
systemctl enable slurmdbd slurmctld
systemctl restart slurmdbd
sleep 3
systemctl restart slurmctld
sleep 3

# The Vantage user a token names (preferred_username).
id -u alice >/dev/null 2>&1 || useradd -m alice

# slurmrestd as the charms and the Vantage image run it: its own user,
# SLURM_JWT=daemon, so it takes each user's token from the request.
id -u slurmrestd >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin slurmrestd
install -d /etc/systemd/system/slurmrestd.service.d
cat >/etc/systemd/system/slurmrestd.service.d/proof.conf <<'UNIT'
[Service]
User=slurmrestd
Group=slurmrestd
Environment=SLURM_JWT=daemon
ExecStart=
ExecStart=/usr/sbin/slurmrestd -a rest_auth/jwt 127.0.0.1:6820
UNIT
systemctl daemon-reload
systemctl enable slurmrestd
systemctl restart slurmrestd

# The stub CDN and realm key endpoint.
install -d -m 0755 /var/lib/stub-cdn
install -m 0755 "$(dirname "$0")/stub_cdn.py" /usr/local/bin/stub_cdn.py
# Its https side (port 8443, the realm's keys for Grafana on the monitoring
# machine too), with a certificate this machine trusts; the proof makes the
# monitoring machine trust it as well.
# Its names: 127.0.0.1, every address of the machine, and the name the proof
# reaches it by ($1), which the module's oidc_base_url uses.
name=${1:-}
covers() {
  [ -z "$name" ] && return 0
  if [[ $name =~ ^[0-9.]+$|: ]]; then
    openssl x509 -in /var/lib/stub-cdn/tls.crt -noout -checkip "$name" | grep -q 'does match'
  else
    openssl x509 -in /var/lib/stub-cdn/tls.crt -noout -checkhost "$name" | grep -q 'does match'
  fi
}
if [ ! -s /var/lib/stub-cdn/tls.crt ] || ! covers; then
  san="IP:127.0.0.1"
  for a in $(hostname -I); do san="$san,IP:$a"; done
  if [ -n "$name" ]; then
    if [[ $name =~ ^[0-9.]+$|: ]]; then san="$san,IP:$name"; else san="$san,DNS:$name"; fi
  fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj /CN=stub-cdn -addext "subjectAltName=$san" \
    -keyout /var/lib/stub-cdn/tls.key -out /var/lib/stub-cdn/tls.crt 2>/dev/null
  install -m 0644 /var/lib/stub-cdn/tls.crt /usr/local/share/ca-certificates/stub-cdn.crt
  update-ca-certificates >/dev/null
fi
cat >/etc/systemd/system/stub-cdn.service <<'UNIT'
[Unit]
Description=Stub Vantage artifact CDN
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/stub_cdn.py 8099 8443 /var/lib/stub-cdn/tls.crt /var/lib/stub-cdn/tls.key
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
# restart: a rerun picks up a changed unit, script or certificate.
systemctl enable stub-cdn.service
systemctl restart stub-cdn.service

# What the node looked like before the module, for the proof to compare with
# after terraform destroy.
install -d -m 0700 /root/slurm-before
cp -p /etc/slurm/slurm.conf /etc/slurm/slurm.conf.site /etc/slurm/slurmdbd.conf /root/slurm-before/

for unit in munge mariadb slurmdbd slurmctld slurmrestd stub-cdn; do
  systemctl is-active --quiet "$unit" || { journalctl -u "$unit" -n 30 --no-pager; echo "$unit is not running" >&2; exit 1; }
done
echo "real Slurm ready: $(sinfo -h -o '%P %a' | head -1)"
