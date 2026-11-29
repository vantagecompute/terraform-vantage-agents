#!/bin/bash
# Rotate Slurm's signing key while nothing is watching, the way it happens when
# the node is down or the key is replaced early in boot. Test use only. Run as
# root on the VM, after the module has been applied; then reboot the VM and run
# verify_boot_sync.sh.
set -euo pipefail

systemctl stop vantage-agents-jwt-key-sync.path
rotated=$(mktemp /etc/slurm/.jwt_hs256.key.XXXXXX)
head -c 32 /dev/urandom >"$rotated"
chown slurm:slurm "$rotated"
chmod 0600 "$rotated"
mv "$rotated" /etc/slurm/jwt_hs256.key
sleep 3

# The premise of the test: with the watcher stopped, the copies are now stale.
# cmp exits 1 only when both files exist and differ; 2 is a missing or
# unreadable file, which would say nothing about a stale copy.
for copy in /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key /etc/vantage/vref-agent/jwt_hs256.key; do
  rc=0
  cmp -s /etc/slurm/jwt_hs256.key "$copy" || rc=$?
  if [ "$rc" -ne 1 ]; then
    echo "$copy is not a stale copy of the key (cmp exit $rc); the test proves nothing" >&2
    exit 1
  fi
done
sha256sum /etc/slurm/jwt_hs256.key | cut -d' ' -f1 >/root/rotated-key.sha256
echo "the key was rotated unseen; both copies are stale"
