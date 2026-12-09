#!/bin/bash
# Undo what the module installed for one component. Run as root by the
# uninstall resources in main.tf when they are destroyed:
#   uninstall.sh reconciler|vref|presence|tunnel|sssd|slurm-jwt|shared [forget]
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
  die "usage: uninstall.sh reconciler|vref|presence|tunnel|sssd|slurm-jwt|shared [forget]"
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
  local state="$STATE_DIR/sssd" pkgs="" extra="" pkg left others
  local sshd_dropin=/etc/ssh/sshd_config.d/99-vantage-sssd.conf
  if [ ! -f "$state/packages" ]; then
    say "no complete record of an SSSD install by the module; nothing to undo"
    rm -rf "$state"
    return 0
  fi
  pkgs=$(cat "$state/packages")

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

  if [ -n "$pkgs" ]; then
    say "removing $pkgs"
    export DEBIAN_FRONTEND=noninteractive
    # shellcheck disable=SC2086 # one word per option and package
    apt-get $APT_WAIT purge -y -qq $pkgs || failed "could not remove $pkgs"
    # The dependencies they brought (sssd, sssd-common, ...) and nothing else:
    # only what autoremove would take and the node did not have before.
    if [ "$FAILED" = 0 ] && [ -f "$state/dpkg.before" ]; then
      for pkg in $(apt-get -s autoremove 2>/dev/null | awk '/^Remv /{print $2}'); do
        grep -qxF "$pkg" "$state/dpkg.before" || extra="$extra $pkg"
      done
      if [ -n "$extra" ]; then
        # shellcheck disable=SC2086
        apt-get $APT_WAIT purge -y -qq $extra || failed "could not remove$extra"
      fi
    fi
    # What autoremove keeps because an installed package only recommends it
    # (libsystemd-shared recommends libpwquality1, which libpam-pwquality
    # brought with sssd): every package the node did not have before that is
    # still marked automatic, as long as purging them removes nothing else.
    if [ "$FAILED" = 0 ] && [ -f "$state/dpkg.before" ]; then
      left=""
      for pkg in $(dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}'); do
        grep -qxF "$pkg" "$state/dpkg.before" && continue
        [ -n "$(apt-mark showauto "$pkg")" ] && left="$left $pkg"
      done
      if [ -n "$left" ]; then
        # shellcheck disable=SC2086
        others=$(apt-get -s purge $left 2>/dev/null | awk '/^Purg /{sub(/:.*/, "", $2); print $2}' | grep -vxF -f <(printf '%s\n' $left) || true)
        if [ -z "$others" ]; then
          # shellcheck disable=SC2086
          apt-get $APT_WAIT purge -y -qq $left || failed "could not remove$left"
        else
          say "left$left in place: removing them would also remove $(tr '\n' ' ' <<<"$others")"
        fi
      fi
    fi
  fi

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
  if [ "$FAILED" = 0 ]; then
    rm -rf "$state"
    say "removed the module's SSSD setup"
  fi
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
  *) die "unknown component $1" ;;
esac

if [ "$FAILED" = 1 ]; then
  die "the uninstall of $1 did not finish (see above); run terraform destroy again once the cause is fixed."
fi
