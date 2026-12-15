#!/bin/bash
# Check what the module left on the node for SSSD. Test use only. Run as root
# on the VM, after the baseline apply:
#   ssh user@vm 'sudo bash -s' < tests/verify_sssd.sh
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
# shellcheck disable=SC2317,SC2329  # called through check()
installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }
# shellcheck disable=SC2317,SC2329  # called through check()
not_world_readable() { [ $((0$(stat -c %a "$1") & 07)) -eq 0 ]; }
state=/var/lib/terraform-vantage-agents/sssd

for pkg in sssd-ldap libnss-sss libpam-sss sssd-tools; do
  check "$pkg is installed" installed "$pkg"
done
check "sssd is running" systemctl is-active sssd.service
check "sssd is enabled" systemctl is-enabled sssd.service
check "sssd.conf is never world-readable" not_world_readable /etc/sssd/sssd.conf
check "sssd binds as the organization's sssd-binder" \
  grep -qxF 'ldap_default_bind_dn      = cn=sssd-binder,ou=ServiceAccounts,ou=org-123,ou=organizations,dc=vantagecompute,dc=ai' /etc/sssd/sssd.conf
check "only users granted this cluster may log in" \
  grep -qxF 'ldap_access_filter = vantageClusterAccess=cn=test-cluster-f007be17-2786-4577-aa91-c3836447feea,ou=Clusters,ou=org-123,ou=organizations,dc=vantagecompute,dc=ai' /etc/sssd/sssd.conf
check "the duplicate memberOf workaround is set" grep -qxF 'ldap_user_member_of = vantageNoMemberOf' /etc/sssd/sssd.conf
check "users resolve through sss before systemd" grep -qxE 'passwd: +files sss systemd' /etc/nsswitch.conf
check "groups resolve through sss before systemd" grep -qxE 'group: +files sss systemd' /etc/nsswitch.conf
check "password hashes never come from sss" grep -qxE 'shadow: +files' /etc/nsswitch.conf
check "home directories are made at first login" grep -q pam_mkhomedir /etc/pam.d/common-session
check "sshd takes keys from LDAP" grep -qxF 'AuthorizedKeysCommand /usr/bin/sss_ssh_authorizedkeys' /etc/ssh/sshd_config.d/99-vantage-sssd.conf
check "sshd accepts its configuration" sshd -t
check "the node's nsswitch.conf was saved" test -s "$state/nsswitch.conf"
check "the packages the module installed were noted" test -f "$state/packages"

exit "$fail"
