#!/bin/bash
# The shared filesystems, served from one machine as the bundle's
# vantage-nfs-server units do: home (no_root_squash, so pam_mkhomedir, as root
# on the Slurm machines, can make each user's directory) and vref-work (1777,
# with this cluster's directory 1777 under it, where vref runs every job).
#
# Each export is open to the listed client addresses only (NFS_CLIENTS): root
# on any machine that can mount home is root on every home directory.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/nfs-server"
EXPORTS=/etc/exports.d/vantage-agents.exports

preflight_base
apt_install_noted "$STATE" nfs-kernel-server
claim_users "$STATE" statd _rpc

# The export directories, noted when the module made them (uninstall keeps
# their data unless it made them and they are empty).
for d in "$NFS_ROOT" "$NFS_ROOT/home" "$NFS_ROOT/vref-work"; do
  if [ ! -d "$d" ]; then
    install -d -m 0755 -o root -g root "$d"
    echo "$d" >>"$STATE/dirs"
  fi
done
chmod 0755 "$NFS_ROOT/home"
chmod 1777 "$NFS_ROOT/vref-work"
install -d -m 1777 -o root -g root "$NFS_ROOT/vref-work/$CLUSTER_ID"

opts_home="rw,sync,no_subtree_check,no_root_squash"
opts_vref="rw,sync,no_subtree_check,root_squash"
{
  echo "# Managed by Terraform (module terraform-vantage-agents). Changes are overwritten."
  line_home="$NFS_ROOT/home"
  line_vref="$NFS_ROOT/vref-work"
  for c in $NFS_CLIENTS; do
    line_home="$line_home $c($opts_home)"
    line_vref="$line_vref $c($opts_vref)"
  done
  echo "$line_home"
  echo "$line_vref"
} >"$HERE/exports"
install -d -m 0755 -o root -g root /etc/exports.d
unit_noted "$STATE" "$HERE/exports" "$EXPORTS"
systemctl enable --now nfs-server.service
exportfs -ra || die "exportfs refused $EXPORTS (see above)."
say "NFS serves $NFS_ROOT/home and $NFS_ROOT/vref-work to: $NFS_CLIENTS"
