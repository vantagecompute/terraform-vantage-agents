#!/bin/bash
# Undo what the module installed for one component. Run as root by the
# uninstall resources in main.tf when they are destroyed:
#   uninstall.sh COMPONENT [forget]
# COMPONENT: reconciler vref presence tunnel sssd slurm-jwt shared node-exporter
# job-exporter alloc-exporter relay-collector slurm-settings nfs-client
# nfs-server monitoring
#
# With "forget" (uninstall_on_destroy = false) it changes nothing on the node
# but the module's own notes about the component, so a later install takes the
# node as it is then, not as it was before the first one.
#
# It stands alone (no lib.sh, no install.env): a destroy-time provisioner can
# see nothing of the module's settings, so everything it needs is either fixed
# here or noted on the node by the install scripts under $STATE_DIR.
#
# Every step tolerates a node that is already partly clean. A step that fails
# makes the script exit non-zero and keeps the notes it needs, so Terraform
# keeps the uninstall resource and the next destroy tries again.
#
# A binary the node had from the Vantage image (see remember_origin in lib.sh)
# keeps its binary, user, units and data: the module's settings go, the
# settings it replaced come back, and the image's units are enabled or disabled
# as they were.
set -uo pipefail
umask 022

STATE_DIR=/var/lib/terraform-vantage-agents
LOCK_FILE=/etc/vantage/artifacts.lock
STAGING_DIR=/var/cache/vantage-agents
RECONCILER_KEY_COPY=/etc/vantage/slurm-accounts-reconciler/jwt_hs256.key
VREF_KEY_COPY=/etc/vantage/vref-agent/jwt_hs256.key
KEY_SYNC=vantage-agents-jwt-key-sync
CA_WATCH=vantage-auth-proxy-slurm-ca
APT_WAIT="-o DPkg::Lock::Timeout=600"
FAILED=0

say() {
  echo "vantage-agents: $*"
}

die() {
  echo "vantage-agents: $*" >&2
  exit 1
}

# A step that did not work: go on with the others, but fail at the end.
failed() {
  echo "vantage-agents: $*" >&2
  FAILED=1
}

[ "$(id -u)" -eq 0 ] || die "the uninstall script must run as root."
if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  die "usage: uninstall.sh COMPONENT [forget]"
fi
[ $# -eq 1 ] || [ "$2" = forget ] || die "unknown mode $2"

# Who brought a binary: "module" or "image". Without a note (a node installed
# by an earlier release of this module), decide the way remember_origin does.
origin_of() {
  local name=$1 unit
  if [ -f "$STATE_DIR/$name.origin" ]; then
    cat "$STATE_DIR/$name.origin"
    return
  fi
  if [ -e "/usr/bin/$name" ]; then
    for unit in "/usr/lib/systemd/system/$name".*; do
      [ -e "$unit" ] && { echo image; return; }
    done
    [ -d /opt/vantage ] && { echo image; return; }
  fi
  echo module
}

disable_units() {
  local unit
  for unit in "$@"; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    systemctl stop "$unit" >/dev/null 2>&1 || true
  done
}

drop_lock_line() {
  local name=$1 tmp
  [ -f "$LOCK_FILE" ] || return 0
  grep -q "^$name " "$LOCK_FILE" || return 0
  tmp=$(mktemp "$LOCK_FILE.XXXXXX") || { failed "could not update $LOCK_FILE"; return; }
  grep -v "^$name " "$LOCK_FILE" >"$tmp"
  chmod 0644 "$tmp"
  mv "$tmp" "$LOCK_FILE" || failed "could not update $LOCK_FILE"
}

remove_user() {
  local name=$1 _
  if id -u "$name" >/dev/null 2>&1; then
    # The units are stopped. Give a process that is still exiting a moment,
    # then end what is left, and wait for it: userdel refuses a user with a
    # process.
    for _ in 1 2 3 4 5; do
      pgrep -u "$name" >/dev/null || break
      sleep 1
    done
    pkill -KILL -u "$name" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      pgrep -u "$name" >/dev/null || break
      sleep 1
    done
    userdel "$name" || failed "could not remove the user $name"
  fi
  if getent group "$name" >/dev/null; then
    groupdel "$name" || failed "could not remove the group $name"
  fi
}

# Whether a component other than the one in state noted the name, in a file
# named one of the rest of the arguments (users, pkg-users, pkg-groups).
noted_elsewhere() {
  local name=$1 state=$2 f args=() mine=()
  shift 2
  for f in "$@"; do
    args+=(--include="$f")
    mine+=(-e "$state/$f")
  done
  grep -rlxF "${args[@]}" -- "$name" "$STATE_DIR" 2>/dev/null \
    | grep -vxF "${mine[@]}" | grep -q .
}

# Whether a package still installed creates the account, in sysusers.d
# (rpcbind's _rpc) or its maintainer scripts (adduser statd in nfs-common's
# postinst): it stays for that package, which would not start without it. Only
# a command that creates it counts, joined across continued lines:
# "prometheus" in python3-prometheus-client's postinst is a package name.
still_needed() {
  local name=$1 re f c
  re=${name//./\\.}
  f=$(grep -lsE "^[[:space:]]*[ugm]!?[[:space:]]+$re([[:space:]]|\$)" /usr/lib/sysusers.d/*.conf 2>/dev/null | head -n1)
  if [ -z "$f" ]; then
    # Not grep -q at the end of the pipe: pipefail would report sed's SIGPIPE.
    # shellcheck disable=SC2143
    while IFS= read -r c; do
      if [ -n "$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$c" \
        | grep -E "(adduser|useradd|addgroup|groupadd)[^#]*[[:space:]]$re([[:space:]\"';]|\$)")" ]; then
        f=$c
        break
      fi
    done < <(grep -lsw -- "$name" /var/lib/dpkg/info/*.preinst /var/lib/dpkg/info/*.postinst 2>/dev/null)
  fi
  [ -n "$f" ] || return 1
  say "kept the account $name: $(basename "$f") still creates it"
}

# The system users and groups the packages' own scripts created (noted by
# install_notes_after in lib.sh): Debian packages never remove them. A user another
# component still claims stays, for that one to remove.
remove_pkg_accounts() {
  local state=$1 name gid
  if [ -f "$state/pkg-users" ]; then
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      if noted_elsewhere "$name" "$state" users pkg-users; then
        say "kept the user $name: another component uses it"
        continue
      fi
      still_needed "$name" && continue
      remove_user "$name"
    done <"$state/pkg-users"
  fi
  if [ -f "$state/pkg-groups" ]; then
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      gid=$(getent group "$name" | cut -d: -f3) || continue
      [ -n "$gid" ] || continue
      noted_elsewhere "$name" "$state" pkg-groups users pkg-users && continue
      still_needed "$name" && continue
      # Still some user's primary group.
      cut -d: -f4 /etc/passwd | grep -qxF "$gid" && continue
      groupdel "$name" || failed "could not remove the group $name"
    done <"$state/pkg-groups"
  fi
}

# Remove one binary that its own systemd-setup installed. Takes the binary
# name and the units the install enabled or noted.
remove_binary() {
  local name=$1 unit f
  shift
  if [ "$(origin_of "$name")" = module ]; then
    disable_units "$@"
    for unit in "$@"; do
      rm -f "/etc/systemd/system/$unit"
    done
    rm -f "/usr/bin/$name" "$STAGING_DIR/$name"
    rm -rf "/etc/vantage/$name" "/var/lib/$name" "/var/log/$name"
    drop_lock_line "$name"
    remove_user "$name"
    say "removed $name"
  else
    for unit in "$@"; do
      systemctl stop "$unit" >/dev/null 2>&1 || true
    done
    # The settings the module wrote go; those it replaced come back.
    if [ -f "$STATE_DIR/$name.settings" ]; then
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        if [ -e "$STATE_DIR/backup$f" ]; then
          cp -p "$STATE_DIR/backup$f" "$f" || failed "could not put back $f"
        else
          rm -f "$f"
        fi
      done <"$STATE_DIR/$name.settings"
    else
      rm -f "/etc/vantage/$name/env"
    fi
    systemctl daemon-reload
    # The image's units as they were before the module.
    for unit in "$@"; do
      if [ -f "$STATE_DIR/$unit.was-enabled" ]; then
        systemctl enable --now "$unit" || failed "could not enable $unit again"
      else
        systemctl disable "$unit" >/dev/null 2>&1 || true
      fi
    done
    say "left $name in place, as it came with the image; took back the module's settings"
  fi
}

# The notes about one binary, once it is removed without a failure.
forget_binary() {
  local name=$1 unit f
  shift
  if [ -f "$STATE_DIR/$name.settings" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] && rm -f "$STATE_DIR/backup$f"
    done <"$STATE_DIR/$name.settings"
  fi
  rm -f "$STATE_DIR/$name.origin" "$STATE_DIR/$name.settings" "$STATE_DIR/$name.restart-pending"
  for unit in "$@"; do
    rm -f "$STATE_DIR/$unit.was-enabled"
  done
}

# Enable again an image unit the install disabled (disable_image_unit).
restore_image_unit() {
  local unit=$1
  if [ -f "$STATE_DIR/$unit.was-enabled" ]; then
    systemctl daemon-reload
    systemctl enable --now "$unit" || failed "could not enable $unit again"
  fi
}

# The key sync unit serves whichever agents still hold a copy of the Slurm
# signing key. Remove it once none does.
remove_key_sync_if_unused() {
  [ -e "$RECONCILER_KEY_COPY" ] || [ -e "$VREF_KEY_COPY" ] && return 0
  if [ -e "/etc/systemd/system/$KEY_SYNC.path" ] || [ -e "/etc/systemd/system/$KEY_SYNC.service" ]; then
    disable_units "$KEY_SYNC.path" "$KEY_SYNC.service"
    rm -f "/etc/systemd/system/$KEY_SYNC.path" "/etc/systemd/system/$KEY_SYNC.service" "/usr/local/sbin/$KEY_SYNC"
    say "removed the Slurm key sync"
  fi
}

# ---- Packages, files and users a component noted (lib.sh) ----------------------

# What purging these packages would also take away, beyond them.
purge_also_takes() {
  # shellcheck disable=SC2086 # one word per package
  apt-get -s purge $1 2>/dev/null | awk '/^Purg /{print $2}' | grep -vxF -f <(printf '%s\n' $1) || true
}

# Remove the packages a component installed (STATE/packages), the
# dependencies they brought (STATE/dpkg.added), then the system users their
# scripts created. Packages another component or the site came to depend on
# since stay, with a message: purging them would take those along.
purge_noted() {
  local state=$1 pkgs others
  [ -f "$state/packages" ] || return 0
  pkgs=$(cat "$state/packages")
  export DEBIAN_FRONTEND=noninteractive
  if [ -n "$pkgs" ]; then
    others=$(purge_also_takes "$pkgs")
    if [ -n "$others" ]; then
      say "left $pkgs in place: removing them would also remove $(tr '\n' ' ' <<<"$others")"
      return 0
    fi
    say "removing $pkgs"
    # shellcheck disable=SC2086 # one word per option and package
    apt-get $APT_WAIT purge -y -qq $pkgs || { failed "could not remove $pkgs"; return; }
  fi
  purge_leftovers "$state"
  # Last, once no daemon of the dependencies runs as them: rpcbind (which
  # nfs-common brings) runs as _rpc and comes back when it is killed.
  remove_pkg_accounts "$state"
}

# Whether one of the component's installs added the package (STATE/dpkg.added),
# or, for notes from an earlier release, the node did not have it before.
added_here() {
  local state=$1 pkg=$2
  if [ -f "$state/dpkg.added" ]; then
    grep -qxF -- "$pkg" "$state/dpkg.added"
  else
    [ -f "$state/dpkg.before" ] && ! grep -qxF -- "$pkg" "$state/dpkg.before"
  fi
}

# The dependencies the component's installs brought, and nothing else: what
# autoremove would take, then what it keeps because an installed package only
# recommends it (libsystemd-shared recommends libpwquality1), one package at a
# time, as long as purging it removes nothing outside the set.
purge_leftovers() {
  local state=$1 extra="" left="" kept="" pkg others changed=1
  [ -f "$state/dpkg.added" ] || [ -f "$state/dpkg.before" ] || return 0
  for pkg in $(apt-get -s autoremove 2>/dev/null | awk '/^Remv /{print $2}'); do
    added_here "$state" "$pkg" && extra="$extra $pkg"
  done
  if [ -n "$extra" ]; then
    # shellcheck disable=SC2086
    apt-get $APT_WAIT purge -y -qq $extra || { failed "could not remove$extra"; return; }
  fi
  for pkg in $(dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}'); do
    added_here "$state" "$pkg" || continue
    [ -n "$(apt-mark showauto "$pkg")" ] && left="$left $pkg"
  done
  while [ "$changed" = 1 ] && [ -n "$left" ] && [ -n "$(purge_also_takes "$left")" ]; do
    changed=0
    for pkg in $left; do
      # shellcheck disable=SC2086,SC2143 # one word per package; -q could end the pipe early, which pipefail reports
      if [ -n "$(purge_also_takes "$pkg" | grep -vxF -f <(printf '%s\n' $left))" ]; then
        # shellcheck disable=SC2086
        left=$(printf '%s\n' $left | grep -vxF "$pkg" | tr '\n' ' ')
        kept="$kept $pkg"
        changed=1
      fi
    done
  done
  [ -z "$kept" ] || say "left$kept in place: other packages need them"
  left=${left% }
  [ -n "$left" ] || return 0
  others=$(purge_also_takes "$left")
  if [ -z "$others" ]; then
    # shellcheck disable=SC2086
    apt-get $APT_WAIT purge -y -qq $left || failed "could not remove $left"
  else
    say "left $left in place: removing them would also remove $(tr '\n' ' ' <<<"$others")"
  fi
}

# The files a component noted (unit_noted), then its system users.
remove_noted() {
  local state=$1 f u others
  if [ -f "$state/files" ]; then
    # The units stop first, so nothing runs from what goes next.
    while IFS= read -r f; do
      case $f in
        *.service | *.timer | *.path | *.socket) disable_units "$(basename "$f")" ;;
      esac
    done <"$state/files"
    # shellcheck disable=SC2094 # the list is only read
    while IFS= read -r f; do
      case $f in /?*) ;; *) continue ;; esac
      # Shared with another component on this machine (Vector, a download): it stays for that one.
      others=$(grep -lxF -- "$f" "$STATE_DIR"/*/files 2>/dev/null | grep -vxF "$state/files" || true)
      [ -z "$others" ] && rm -rf -- "$f"
    done <"$state/files"
  fi
  systemctl daemon-reload
  if [ -f "$state/users" ]; then
    while IFS= read -r u; do
      [ -n "$u" ] || continue
      if noted_elsewhere "$u" "$state" users pkg-users; then
        say "kept the user $u: another component uses it"
        continue
      fi
      still_needed "$u" && continue
      remove_user "$u"
    done <"$state/users"
  fi
}

# A component's notes, once it is removed, and the module's directories when
# nothing is left in them (machines other than host have no shared uninstall).
forget_component() {
  local state=$1
  [ "$FAILED" = 0 ] || return 0
  rm -rf "$state"
  rmdir "$STATE_DIR/backup" "$STATE_DIR" "$STAGING_DIR" /etc/vantage 2>/dev/null || true
}

# ---- Components ----------------------------------------------------------------

RECONCILER_UNITS="slurm-accounts-reconciler.service"
VREF_UNITS="vref-agent.timer vref-agent.path vref-agent.service"
PRESENCE_UNITS="cluster-presence-agent.timer cluster-presence-agent.service"

uninstall_reconciler() {
  local origin
  origin=$(origin_of slurm-accounts-reconciler)
  # shellcheck disable=SC2086 # one word per unit
  remove_binary slurm-accounts-reconciler $RECONCILER_UNITS
  if [ "$origin" = module ]; then
    rm -f "$RECONCILER_KEY_COPY" /etc/systemd/system/slurm-accounts-reconciler.service.d/10-vantage-agents.conf
    rmdir /etc/systemd/system/slurm-accounts-reconciler.service.d 2>/dev/null || true
  fi
  remove_key_sync_if_unused
  systemctl daemon-reload
  restore_image_unit slurm-accounts-reconciler.path
  if [ "$FAILED" = 0 ]; then
    # shellcheck disable=SC2086
    forget_binary slurm-accounts-reconciler $RECONCILER_UNITS slurm-accounts-reconciler.path
  fi
}

uninstall_vref() {
  local origin
  origin=$(origin_of vref-agent)
  # shellcheck disable=SC2086 # one word per unit
  remove_binary vref-agent $VREF_UNITS
  if [ "$origin" = module ]; then
    rm -f "$VREF_KEY_COPY" /etc/tmpfiles.d/vref-agent.conf
    rm -rf /run/vref-agent
    # The slurmctld wake-up hook stays while the Slurm configuration names it:
    # removing a configured PrologSlurmctld or EpilogSlurmctld breaks every job.
    if grep -rqs vref-agent-wake /etc/slurm /var/spool/slurmd/conf-cache /run/slurm/conf /var/run/slurm/conf 2>/dev/null; then
      say "left /usr/libexec/vref-agent, as the Slurm configuration still names vref-agent-wake"
    else
      rm -rf /usr/libexec/vref-agent
    fi
  fi
  remove_key_sync_if_unused
  systemctl daemon-reload
  if [ "$FAILED" = 0 ]; then
    # shellcheck disable=SC2086
    forget_binary vref-agent $VREF_UNITS
  fi
}

uninstall_presence() {
  # shellcheck disable=SC2086 # one word per unit
  remove_binary cluster-presence-agent $PRESENCE_UNITS
  systemctl daemon-reload
  if [ "$FAILED" = 0 ]; then
    # shellcheck disable=SC2086
    forget_binary cluster-presence-agent $PRESENCE_UNITS
  fi
}

uninstall_tunnel() {
  local proxy_origin
  proxy_origin=$(origin_of vantage-auth-proxy)
  # The tunnel first, so no traffic arrives while the proxy goes.
  remove_binary vantage-tunnel-client vantage-tunnel-client.service
  disable_units "$CA_WATCH.path" "$CA_WATCH.service"
  rm -f "/etc/systemd/system/$CA_WATCH.path" "/etc/systemd/system/$CA_WATCH.service"
  remove_binary vantage-auth-proxy vantage-auth-proxy.service
  if [ "$proxy_origin" = module ]; then
    rm -rf /etc/systemd/system/vantage-auth-proxy.service.d
  fi
  systemctl daemon-reload
  restore_image_unit vantage-tunnel-client.path
  restore_image_unit vantage-auth-proxy.path
  if [ "$FAILED" = 0 ]; then
    forget_binary vantage-tunnel-client vantage-tunnel-client.service vantage-tunnel-client.path
    forget_binary vantage-auth-proxy vantage-auth-proxy.service vantage-auth-proxy.path
  fi
}

uninstall_sssd() {
  local state="$STATE_DIR/sssd"
  local sshd_dropin=/etc/ssh/sshd_config.d/99-vantage-sssd.conf
  if [ ! -f "$state/packages" ]; then
    say "no complete record of an SSSD install by the module; nothing to undo"
    rm -rf "$state"
    return 0
  fi

  if [ -e "$sshd_dropin" ]; then
    rm -f "$sshd_dropin"
    if sshd -t 2>/dev/null; then
      systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null || true
    fi
  fi

  if [ "$(cat "$state/mkhomedir" 2>/dev/null)" = disabled ]; then
    pam-auth-update --disable mkhomedir || true
    if grep -qs pam_mkhomedir /etc/pam.d/common-session; then
      say "pam_mkhomedir is still in /etc/pam.d/common-session (local changes kept pam-auth-update from removing it); remove it yourself if the node should not make home directories"
    fi
  fi

  systemctl stop sssd.service >/dev/null 2>&1 || true
  if [ -f "$state/sssd.conf" ]; then
    install -D -m 0600 -o root -g root "$state/sssd.conf" /etc/sssd/sssd.conf || failed "could not put back the node's sssd.conf"
  else
    rm -f /etc/sssd/sssd.conf
  fi
  find /var/lib/sss/db -maxdepth 1 -type f -delete 2>/dev/null || true

  purge_noted "$state"

  # sssd that was there before the module goes back to how it was.
  if systemctl cat sssd.service >/dev/null 2>&1; then
    if [ "$(cat "$state/sssd.service" 2>/dev/null)" = enabled ]; then
      systemctl enable sssd.service >/dev/null 2>&1 || true
      systemctl restart sssd.service || failed "could not restart the node's own sssd"
    else
      systemctl disable --now sssd.service >/dev/null 2>&1 || true
    fi
  fi

  # Last: removing libnss-sss edits nsswitch.conf too.
  if [ -f "$state/nsswitch.conf" ]; then
    cp -p "$state/nsswitch.conf" /etc/nsswitch.conf || failed "could not put back /etc/nsswitch.conf"
  fi
  forget_component "$state"
  [ "$FAILED" = 0 ] && say "removed the module's SSSD setup"
}

# Slurm's token settings (configure_slurm_jwt): slurm_jwt.py takes back what it
# merged into AuthAltTypes and AuthAltParameters, restarts slurmctld and
# slurmdbd, then removes the key file it wrote.
uninstall_slurm_jwt() {
  local state="$STATE_DIR/slurm-jwt" refresh=vantage-slurm-jwks-refresh
  # No refresh while the settings change.
  disable_units "$refresh.timer" "$refresh.service"
  if [ -f "$state/slurm_jwt.py" ]; then
    python3 -I "$state/slurm_jwt.py" remove --state "$state" || failed "could not put back Slurm's own token settings"
  fi
  if [ "$FAILED" = 1 ]; then
    # Slurm still checks Vantage tokens, so keep its keys fresh for the retry.
    [ -e "/etc/systemd/system/$refresh.timer" ] && systemctl enable --now "$refresh.timer"
    return
  fi
  rm -f "/etc/systemd/system/$refresh.service" "/etc/systemd/system/$refresh.timer"
  rm -rf "$state"
  rmdir "$STATE_DIR" 2>/dev/null || true
  systemctl daemon-reload
}

# ---- Monitoring, exporters, job logs, shared storage, Slurm settings -----------------

uninstall_node_exporter() {
  local state="$STATE_DIR/node-exporter"
  purge_noted "$state"
  forget_component "$state"
}

uninstall_job_exporter() {
  local state="$STATE_DIR/job-exporter"
  remove_noted "$state"
  purge_noted "$state"
  forget_component "$state"
}

uninstall_alloc_exporter() {
  local state="$STATE_DIR/alloc-exporter"
  remove_noted "$state"
  forget_component "$state"
}

uninstall_relay_collector() {
  local state="$STATE_DIR/relay-collector"
  remove_noted "$state"
  if [ -f "$state/qlen.before" ]; then
    sysctl -q -w "net.unix.max_dgram_qlen=$(cat "$state/qlen.before")" || true
  fi
  forget_component "$state"
}

uninstall_slurm_settings() {
  local state="$STATE_DIR/slurm-settings"
  if [ -f "$state/slurm_settings.py" ]; then
    python3 -I "$state/slurm_settings.py" remove --state "$state" || failed "could not put back Slurm's own settings"
  fi
  forget_component "$state"
}

uninstall_nfs_client() {
  local state="$STATE_DIR/nfs-client" point user _
  if [ -f "$state/mounts" ]; then
    while IFS= read -r point; do
      [ -n "$point" ] || continue
      # The NFS mount, then the automount systemd made from fstab under it.
      for _ in 1 2 3; do
        findmnt -n -t nfs4,autofs "$point" >/dev/null || break
        umount "$point" 2>/dev/null || break
      done
      if findmnt -n -t nfs4,autofs "$point" >/dev/null; then
        # Still in use (a shell in a home directory): detach it now, and the
        # last user lets go of it. The data is on the server.
        say "$point is in use; detaching it"
        for _ in 1 2 3; do
          findmnt -n -t nfs4,autofs "$point" >/dev/null || break
          umount -l "$point" 2>/dev/null || break
        done
      fi
      findmnt -n -t nfs4,autofs "$point" >/dev/null && failed "could not unmount $point"
    done <"$state/mounts"
  fi
  [ "$FAILED" = 0 ] || return 0
  if grep -q ' # terraform-vantage-agents$' /etc/fstab; then
    grep -v ' # terraform-vantage-agents$' /etc/fstab >"$state/fstab.new" && cat "$state/fstab.new" >/etc/fstab
    rm -f "$state/fstab.new"
    systemctl daemon-reload
  fi
  if [ -f "$state/made" ]; then
    while IFS= read -r point; do
      [ -n "$point" ] || continue
      rmdir "$point" 2>/dev/null || true
    done <"$state/made"
  fi
  # The keys stay readable from /home again before sshd stops looking here.
  if [ -e /etc/ssh/sshd_config.d/98-vantage-agents-keys.conf ]; then
    rm -f /etc/ssh/sshd_config.d/98-vantage-agents-keys.conf
    if sshd -t 2>/dev/null; then
      systemctl reload ssh.service 2>/dev/null || systemctl reload sshd.service 2>/dev/null || true
    fi
  fi
  if [ -f "$state/keys" ]; then
    while IFS= read -r user; do
      [ -n "$user" ] && rm -f "/etc/ssh/authorized_keys/$user"
    done <"$state/keys"
    rmdir /etc/ssh/authorized_keys 2>/dev/null || true
  fi
  purge_noted "$state"
  forget_component "$state"
}

uninstall_nfs_server() {
  local state="$STATE_DIR/nfs-server" d
  remove_noted "$state"
  exportfs -ra 2>/dev/null || true
  # Data stays: only the directories the module made, and only while empty.
  if [ -f "$state/dirs" ]; then
    for d in $(tac "$state/dirs"); do
      [ -d "$d" ] || continue
      case $d in */vref-work) rmdir "$d"/* 2>/dev/null || true ;; esac
      rmdir "$d" 2>/dev/null || say "left $d in place: it holds data"
    done
  fi
  purge_noted "$state"
  forget_component "$state"
}

# A Grafana the machine had before the module: its data sources and the logs
# organization go through its API (deleting the provisioning file does not
# delete a data source). The teams and folders the team sync made stay: they
# hold dashboards people may have changed.
grafana_site_cleanup() {
  local state=$1 addr cfg id uid
  [ -s "$state/grafana-admin-password" ] || return 0
  addr=$(sed -n 's/^GF_SERVER_HTTP_ADDR=//p' /etc/grafana/vantage-agents.env 2>/dev/null)
  [ -n "$addr" ] || return 0
  cfg=$(mktemp)
  printf 'user = "admin:%s"\n' "$(cat "$state/grafana-admin-password")" >"$cfg"
  if ! curl -fsS -o /dev/null -K "$cfg" "http://$addr:3000/api/user" 2>/dev/null; then
    say "left the module's data sources and logs organization in Grafana: it does not answer on $addr:3000"
    rm -f "$cfg"
    return 0
  fi
  for uid in prometheus influxdb loki; do
    curl -fsS -o /dev/null -K "$cfg" -X DELETE "http://$addr:3000/api/datasources/uid/$uid" 2>/dev/null || true
  done
  id=$(curl -fsS -K "$cfg" "http://$addr:3000/api/orgs/name/Slurm%20job%20logs" 2>/dev/null \
    | python3 -I -c 'import json, sys; print(int(json.load(sys.stdin)["id"]))' 2>/dev/null) || id=""
  if [ -n "$id" ]; then
    curl -fsS -o /dev/null -K "$cfg" -X DELETE "http://$addr:3000/api/orgs/$id" || failed "could not remove the Slurm job logs organization from Grafana"
  fi
  rm -f "$cfg"
  say "removed the module's data sources and logs organization from the machine's Grafana; its synced teams and folders stay"
}

uninstall_monitoring() {
  local state="$STATE_DIR/monitoring" grafana_ours=0 influx_ours=0
  [ "$(cat "$state/grafana-apt/packages" 2>/dev/null)" = grafana ] && grafana_ours=1
  [ "$(cat "$state/influx/packages" 2>/dev/null)" = influxdb ] && influx_ours=1
  # vantage-grafana-log-org: an earlier release's, on a machine this release never ran on.
  disable_units vantage-grafana-teams.timer vantage-grafana-teams.service vantage-grafana-log-org.timer vantage-loki-gate.service
  if [ -e "$state/reconciler" ]; then
    disable_units vantage-grafana-reconciler.service
    drop_lock_line vantage-grafana-reconciler
  fi
  [ "$grafana_ours" = 1 ] || grafana_site_cleanup "$state"
  remove_noted "$state"
  # The drop-in directory, when nothing of the site's is in it.
  rmdir /etc/systemd/system/grafana-server.service.d 2>/dev/null || true
  if [ "$influx_ours" = 1 ]; then
    disable_units influxdb.service
    # The package's postrm runs "systemctl disable influxdb" after dpkg has
    # removed the unit, and fails with it: a copy in /run keeps the unit
    # known while the scripts run.
    if [ -e /usr/lib/systemd/system/influxdb.service ]; then
      cp /usr/lib/systemd/system/influxdb.service /run/systemd/system/influxdb.service
      systemctl daemon-reload
    fi
    purge_noted "$state/influx"
    rm -f /run/systemd/system/influxdb.service
    systemctl daemon-reload
    rm -rf /var/lib/influxdb /etc/influxdb
  fi
  if [ "$grafana_ours" = 1 ]; then
    disable_units grafana-server.service
    purge_noted "$state/grafana-apt"
    rm -rf /var/lib/grafana /etc/grafana /var/log/grafana /etc/default/grafana-server
  else
    # The site's Grafana, back to its own settings (an earlier release of the
    # module wrote them into /etc/default/grafana-server).
    if [ -f /etc/default/grafana-server ]; then
      sed -i '/^# --- terraform-vantage-agents (managed) BEGIN ---$/,/^# --- terraform-vantage-agents (managed) END ---$/d' /etc/default/grafana-server
    fi
    systemctl try-restart grafana-server.service || true
  fi
  rm -rf /etc/vantage/grafana-teams /opt/vantage-agents/grafana-log-org
  rmdir /opt/vantage-agents 2>/dev/null || true
  # shellcheck disable=SC2086 # one word per option
  apt-get $APT_WAIT update -qq >/dev/null 2>&1 || true
  purge_noted "$state/apt"
  purge_noted "$state/apt-gate"
  forget_component "$state"
}

uninstall_shared() {
  remove_key_sync_if_unused
  rm -rf "$STAGING_DIR" /tmp/vantage-agents-reconciler /tmp/vantage-agents-vref-agent \
    /tmp/vantage-agents-presence-agent /tmp/vantage-agents-tunnel /tmp/vantage-agents-sssd \
    /tmp/vantage-agents-slurm-jwt
  # Shared with v8x, the Ansible roles and the charms: only when nothing is left.
  if [ -f "$LOCK_FILE" ] && [ ! -s "$LOCK_FILE" ]; then
    rm -f "$LOCK_FILE"
  fi
  rmdir /etc/vantage 2>/dev/null || true
  # The notes of a component whose uninstall failed stay for its retry.
  rmdir "$STATE_DIR/backup" "$STATE_DIR" 2>/dev/null || true
  systemctl daemon-reload
  systemctl reset-failed >/dev/null 2>&1 || true
  say "removed the module's shared files"
}

# ---- forget: uninstall_on_destroy = false -----------------------------------------

forget() {
  case $1 in
    reconciler)
      # shellcheck disable=SC2086
      forget_binary slurm-accounts-reconciler $RECONCILER_UNITS slurm-accounts-reconciler.path
      ;;
    vref)
      # shellcheck disable=SC2086
      forget_binary vref-agent $VREF_UNITS
      ;;
    presence)
      # shellcheck disable=SC2086
      forget_binary cluster-presence-agent $PRESENCE_UNITS
      ;;
    tunnel)
      forget_binary vantage-tunnel-client vantage-tunnel-client.service vantage-tunnel-client.path
      forget_binary vantage-auth-proxy vantage-auth-proxy.service vantage-auth-proxy.path
      ;;
    sssd) rm -rf "$STATE_DIR/sssd" ;;
    slurm-settings)
      if [ -f "$STATE_DIR/slurm-settings/slurm_settings.py" ]; then
        python3 -I "$STATE_DIR/slurm-settings/slurm_settings.py" forget --state "$STATE_DIR/slurm-settings" || die "could not update the notes about Slurm's settings"
      fi
      rm -rf "$STATE_DIR/slurm-settings"
      ;;
    node-exporter | job-exporter | alloc-exporter | relay-collector | nfs-client | nfs-server | monitoring)
      rm -rf "${STATE_DIR:?}/$1"
      ;;
    slurm-jwt)
      # Slurm keeps the settings and the hourly refresh; a later remove takes
      # Slurm as it is now.
      if [ -f "$STATE_DIR/slurm-jwt/slurm_jwt.py" ]; then
        python3 -I "$STATE_DIR/slurm-jwt/slurm_jwt.py" forget --state "$STATE_DIR/slurm-jwt" || die "could not update the notes about Slurm's token settings"
      fi
      ;;
    # Not the slurm-jwt notes: the refresh that forget leaves running reads them.
    shared) find "$STATE_DIR" -mindepth 1 -maxdepth 1 ! -name slurm-jwt -exec rm -rf {} + 2>/dev/null; rmdir "$STATE_DIR" 2>/dev/null || true ;;
    *) die "unknown component $1" ;;
  esac
  say "uninstall_on_destroy is false: left $1 in place and forgot the module's notes about it"
}

if [ "${2:-}" = forget ]; then
  forget "$1"
  exit 0
fi

case $1 in
  reconciler) uninstall_reconciler ;;
  vref) uninstall_vref ;;
  presence) uninstall_presence ;;
  tunnel) uninstall_tunnel ;;
  sssd) uninstall_sssd ;;
  slurm-jwt) uninstall_slurm_jwt ;;
  shared) uninstall_shared ;;
  node-exporter) uninstall_node_exporter ;;
  job-exporter) uninstall_job_exporter ;;
  alloc-exporter) uninstall_alloc_exporter ;;
  relay-collector) uninstall_relay_collector ;;
  slurm-settings) uninstall_slurm_settings ;;
  nfs-client) uninstall_nfs_client ;;
  nfs-server) uninstall_nfs_server ;;
  monitoring) uninstall_monitoring ;;
  *) die "unknown component $1" ;;
esac

if [ "$FAILED" = 1 ]; then
  die "the uninstall of $1 did not finish (see above); run terraform destroy again once the cause is fixed."
fi
