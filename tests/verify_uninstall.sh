#!/bin/bash
# Check that terraform destroy took away what the module installed and put back
# what it changed. Test use only. Run as root on the VM, after the destroy:
#   ssh user@vm 'sudo bash -s' < tests/verify_uninstall.sh
# prepare.sh saved the node's state before the first apply in
# /root/vantage-agents-before.
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
# shellcheck disable=SC2317,SC2329  # called through check()
gone() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
# shellcheck disable=SC2317,SC2329  # called through check()
no_unit() { ! systemctl cat "$1" >/dev/null 2>&1; }
before=/root/vantage-agents-before

for name in slurm-accounts-reconciler vref-agent cluster-presence-agent vantage-auth-proxy vantage-tunnel-client; do
  check "/usr/bin/$name is gone" gone "/usr/bin/$name"
  check "the user $name is gone" bash -c "! getent passwd $name"
  check "the group $name is gone" bash -c "! getent group $name"
  check "/etc/vantage/$name is gone" gone "/etc/vantage/$name"
  check "/var/lib/$name is gone" gone "/var/lib/$name"
  check "/var/log/$name is gone" gone "/var/log/$name"
  check "$name has no lock line" bash -c "! grep -qs '^$name ' /etc/vantage/artifacts.lock"
done
for unit in slurm-accounts-reconciler.service vref-agent.service vref-agent.timer vref-agent.path \
  cluster-presence-agent.service cluster-presence-agent.timer vantage-auth-proxy.service \
  vantage-tunnel-client.service vantage-agents-jwt-key-sync.path vantage-agents-jwt-key-sync.service \
  vantage-auth-proxy-slurm-ca.path vantage-auth-proxy-slurm-ca.service; do
  check "$unit is gone" no_unit "$unit"
done
for path in /etc/systemd/system/slurm-accounts-reconciler.service.d /etc/systemd/system/vantage-auth-proxy.service.d \
  /usr/local/sbin/vantage-agents-jwt-key-sync /etc/tmpfiles.d/vref-agent.conf /run/vref-agent /usr/libexec/vref-agent \
  /var/cache/vantage-agents /var/lib/terraform-vantage-agents /etc/vantage/artifacts.lock /etc/vantage; do
  check "$path is gone" gone "$path"
done
check "no staging or uninstall directory is left behind" bash -c '! ls -d /tmp/vantage-agents-* 2>/dev/null | grep -q .'

# SSSD: back to how prepare.sh found the node.
check "nsswitch.conf is the node's own again" cmp "$before/nsswitch.conf" /etc/nsswitch.conf
check "the sshd drop-in is gone" gone /etc/ssh/sshd_config.d/99-vantage-sssd.conf
check "sshd accepts its configuration" sshd -t
check "sssd.conf is gone" gone /etc/sssd/sssd.conf
if [ "$(cat "$before/mkhomedir")" = disabled ]; then
  check "pam_mkhomedir is off again" bash -c '! grep -q pam_mkhomedir /etc/pam.d/common-session'
fi
dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}' | sort >/tmp/packages.after
check "no package the module installed is left" bash -c "comm -13 $before/packages /tmp/packages.after | grep -q . && exit 1 || exit 0"
comm -13 "$before/packages" /tmp/packages.after | sed 's/^/      left behind: /'
rm -f /tmp/packages.after

# What the node had before the module stays.
check "Slurm's signing key is untouched" test -s /etc/slurm/jwt_hs256.key
check "the slurm user is untouched" getent passwd slurm

exit "$fail"
