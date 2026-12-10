#!/bin/bash
# SSSD against the organization's Vantage LDAP directory, configured as the
# vantage-sssd Juju charm configures it: users and groups through NSS, logins
# through PAM with a home directory made at first login, and SSH public keys
# from LDAP. Unlike the charm, it notes what the node had before, so
# scripts/uninstall.sh can put it back.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

PACKAGES="sssd-ldap libnss-sss libpam-sss sssd-tools"
SSSD_STATE="$STATE_DIR/sssd"
SSHD_DROPIN=/etc/ssh/sshd_config.d/99-vantage-sssd.conf
# apt-get, unlike apt, does not wait for the dpkg lock, which unattended
# upgrades often hold on a node that has just booted.
APT_WAIT="-o DPkg::Lock::Timeout=600"

preflight_base
install -d -m 0700 -o root -g root "$SSSD_STATE"

# ---- What the node had before, noted once, on the first install ---------------

if [ ! -f "$SSSD_STATE/packages" ]; then
  missing=""
  for pkg in $PACKAGES; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing="$missing $pkg"
  done
  # Every package the node has now, so removal takes away only the
  # dependencies the module's packages brought.
  dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}' | sort >"$SSSD_STATE/dpkg.before"
  # Only what the module installs here is removed again. Written last: it marks
  # the record as complete.
  echo "${missing# }" >"$SSSD_STATE/packages"
fi
# Before the packages: libnss-sss edits nsswitch.conf when it is installed.
if [ ! -f "$SSSD_STATE/nsswitch.conf" ] && [ -f /etc/nsswitch.conf ]; then
  cp -p /etc/nsswitch.conf "$SSSD_STATE/nsswitch.conf"
fi
if [ ! -f "$SSSD_STATE/sssd.conf.decided" ]; then
  [ -f /etc/sssd/sssd.conf ] && cp -p /etc/sssd/sssd.conf "$SSSD_STATE/sssd.conf"
  touch "$SSSD_STATE/sssd.conf.decided"
fi
if [ ! -f "$SSSD_STATE/mkhomedir" ]; then
  if grep -qs pam_mkhomedir /etc/pam.d/common-session; then echo enabled; else echo disabled; fi >"$SSSD_STATE/mkhomedir"
fi
if [ ! -f "$SSSD_STATE/sssd.service" ]; then
  if systemctl is-enabled --quiet sssd.service 2>/dev/null; then echo enabled; else echo disabled; fi >"$SSSD_STATE/sssd.service"
fi

# ---- Packages ----------------------------------------------------------------

missing=""
for pkg in $PACKAGES; do
  dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing="$missing $pkg"
done
if [ -n "$missing" ]; then
  say "installing$missing"
  export DEBIAN_FRONTEND=noninteractive
  install_notes_before "$SSSD_STATE"
  # shellcheck disable=SC2086 # one word per option and package
  apt-get $APT_WAIT update -qq
  # shellcheck disable=SC2086
  apt-get $APT_WAIT install -y -qq $missing
  install_notes_after "$SSSD_STATE"
fi

# ---- NSS -------------------------------------------------------------------------
# sss before systemd: with systemd first, systemd-userdbd can claim the LDAP
# users' IDs and stall logins (SSH authenticates, then no prompt). shadow stays
# files only, so no password hash is ever served from SSSD.
cat >"$HERE/nsswitch.conf" <<'NSS'
# Managed by Terraform (module terraform-vantage-agents). Changes are overwritten.
passwd:     files sss systemd
shadow:     files
group:      files sss systemd
hosts:      files myhostname resolve [!UNAVAIL=return] dns
services:   files sss
netgroup:   files sss
automount:  files sss

aliases:    files
ethers:     files
gshadow:    files
networks:   files dns
protocols:  files
publickey:  files
rpc:        files
NSS
install_file "$HERE/nsswitch.conf" /etc/nsswitch.conf 0644 root root

# ---- PAM: make a home directory at first login ---------------------------------
pam-auth-update --enable mkhomedir
# pam-auth-update leaves PAM alone, and still succeeds, when the common-*
# files have local changes.
grep -qs pam_mkhomedir /etc/pam.d/common-session \
  || die "pam-auth-update did not enable pam_mkhomedir: /etc/pam.d/common-* have local changes. Add 'session optional pam_mkhomedir.so' to /etc/pam.d/common-session yourself, or run pam-auth-update --force --enable mkhomedir, and apply again."

# ---- SSH: public keys from LDAP --------------------------------------------------
cat >"$HERE/sshd.conf" <<'SSHD'
# Managed by Terraform (module terraform-vantage-agents). Changes are overwritten.
PubkeyAuthentication yes
AuthorizedKeysCommand /usr/bin/sss_ssh_authorizedkeys
AuthorizedKeysCommandUser root
SSHD
CHANGED=0
install_file "$HERE/sshd.conf" "$SSHD_DROPIN" 0644 root root
if [ "$CHANGED" = 1 ]; then
  sshd -t || die "sshd rejects its configuration with $SSHD_DROPIN in place; not reloading it."
  systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null \
    || say "could not reload sshd; the LDAP SSH keys apply after its next restart"
fi

# ---- sssd.conf ---------------------------------------------------------------------
# sssd runs as its own user and, when it starts, makes its configuration
# root:sssd 0640. Writing it that way keeps a rerun from seeing a change.
CHANGED=0
group=root
mode=0600
if getent group sssd >/dev/null; then
  group=sssd
  mode=0640
fi
install_file "$HERE/sssd.conf" /etc/sssd/sssd.conf "$mode" root "$group"
if [ "$CHANGED" = 1 ]; then
  # A cache built from the old settings keeps id working while
  # sss_ssh_authorizedkeys returns nothing, and sss_cache -E does not reliably
  # clear the ssh responder. Start from an empty cache.
  systemctl stop sssd.service || true
  find /var/lib/sss/db -maxdepth 1 -type f -delete 2>/dev/null || true
fi
systemctl enable --now sssd.service || true
sleep 2
if ! systemctl is-active --quiet sssd.service; then
  journalctl -u sssd.service -n 20 --no-pager >&2 || true
  die "sssd did not start. Its last log lines are above."
fi
say "sssd is configured for $SSSD_DOMAIN"
