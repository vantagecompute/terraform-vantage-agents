#!/bin/bash
# Mount the shared filesystems (nfs_server.sh) on a Slurm machine, as the
# bundle's filesystem-client units do. MOUNTS lists them: home, vref-work.
#
# /home over NFS hides the machine's own /home, and with it each local user's
# ~/.ssh/authorized_keys: SSH as ubuntu (juju ssh, and this module) would stop
# working. So before the mount, local users' keys are copied to
# /etc/ssh/authorized_keys/<user>, and sshd reads keys from there too. The
# copies are taken while /home is still the machine's own.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/nfs-client"
KEYS_DIR=/etc/ssh/authorized_keys
SSHD_DROPIN=/etc/ssh/sshd_config.d/98-vantage-agents-keys.conf
FSTAB_MARK="# terraform-vantage-agents"

preflight_base
apt_install_noted "$STATE" nfs-common
claim_users "$STATE" statd _rpc

case $NFS_SERVER in *:*) server="[$NFS_SERVER]" ;; *) server=$NFS_SERVER ;; esac

mount_one() {
  local point=$2 src="$server:$NFS_ROOT/$1" line
  line="$src $point nfs4 rw,hard,_netdev,x-systemd.automount,nofail 0 0 $FSTAB_MARK"
  if ! grep -qxF "$line" /etc/fstab; then
    # Another fstab line for the same mount point that is not the module's:
    # the site mounts something there already.
    if awk -v p="$point" '$1 !~ /^#/ && $2 == p' /etc/fstab | grep -vqF "$FSTAB_MARK"; then
      die "/etc/fstab already mounts something at $point on $(hostname); the module does not replace it."
    fi
    cp -p /etc/fstab "$STATE/fstab.tmp"
    grep -v " $point nfs4 .*$FSTAB_MARK\$" "$STATE/fstab.tmp" >"$STATE/fstab.new" || true
    echo "$line" >>"$STATE/fstab.new"
    cat "$STATE/fstab.new" >/etc/fstab
    rm -f "$STATE/fstab.tmp" "$STATE/fstab.new"
  fi
  if [ ! -d "$point" ]; then
    install -d -m 0755 "$point"
    echo "$point" >>"$STATE/made"
  fi
  if ! findmnt -n -t nfs4 "$point" >/dev/null; then
    if findmnt -n "$point" >/dev/null; then
      die "$point is already a mount point on $(hostname) ($(findmnt -n -o SOURCE "$point")); the module does not mount over it."
    fi
    mount -t nfs4 -o rw,hard "$src" "$point" || die "could not mount $src at $point."
  fi
  echo "$point" >>"$STATE/mounts.tmp"
}

rm -f "$STATE/mounts.tmp"
for m in $MOUNTS; do
  case $m in
    home)
      # Keys first, while the local /home is still visible.
      install -d -m 0755 -o root -g root "$KEYS_DIR"
      if ! findmnt -n -t nfs4 /home >/dev/null; then
        while IFS=: read -r user _ uid _ _ home _; do
          [ "$uid" -ge 1000 ] 2>/dev/null || continue
          case $home in /home/*) ;; *) continue ;; esac
          [ -s "$home/.ssh/authorized_keys" ] || continue
          install -m 0644 -o root -g root "$home/.ssh/authorized_keys" "$KEYS_DIR/$user"
          grep -qxF "$user" "$STATE/keys" 2>/dev/null || echo "$user" >>"$STATE/keys"
        done </etc/passwd
      fi
      cat >"$HERE/keys.conf" <<SSHD
# Managed by Terraform (module terraform-vantage-agents). Changes are overwritten.
# /home is shared over NFS: local users' keys are kept here as well.
AuthorizedKeysFile .ssh/authorized_keys $KEYS_DIR/%u
SSHD
      CHANGED=0
      install_file "$HERE/keys.conf" "$SSHD_DROPIN" 0644 root root
      if [ "$CHANGED" = 1 ]; then
        sshd -t || die "sshd rejects its configuration with $SSHD_DROPIN in place; not mounting /home."
        systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null || true
      fi
      # sshd takes the first AuthorizedKeysFile it reads: a site drop-in that
      # sorts earlier would win, and the mount would lock everyone out.
      sshd -T 2>/dev/null | grep -i '^authorizedkeysfile ' | grep -qF "$KEYS_DIR/%u" \
        || die "sshd does not read $KEYS_DIR/%u (another AuthorizedKeysFile setting comes first: sshd -T | grep -i authorizedkeysfile); not mounting /home, which would hide the keys."
      mount_one home /home
      ;;
    vref-work) mount_one vref-work "$VREF_WORK_ROOT" ;;
    *) die "unknown shared filesystem $m" ;;
  esac
done
mv "$STATE/mounts.tmp" "$STATE/mounts"
say "mounted $MOUNTS from $NFS_SERVER"
