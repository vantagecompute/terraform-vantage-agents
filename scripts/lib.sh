# shellcheck shell=bash disable=SC2034
# Shared helpers for the install scripts. Sourced, never run on its own.
#
# Terraform uploads this file, install.env (settings, 0600) and one install
# script into a private staging directory on the node, runs the script as root,
# and the script removes the staging directory when it ends, so the secrets in
# install.env do not stay behind.

set -euo pipefail
umask 022

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
trap 'rm -rf "$HERE"' EXIT
# shellcheck disable=SC1091
. "$HERE/install.env"
AUTH_HEADER_FILE="$HERE/auth.header"

# Set to 1 by anything that changes the node. Scripts use it to decide whether
# a service needs a restart.
CHANGED=0

die() {
  echo "vantage-agents: $*" >&2
  exit 1
}

say() {
  echo "vantage-agents: $*"
}

sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

# Fail early, with a clear message, when the node is not what this module
# needs. preflight_base checks what every component needs; preflight adds what
# the agents that talk to Slurm need.
preflight_base() {
  [ "$(id -u)" -eq 0 ] || die "the install script must run as root."

  # shellcheck disable=SC1091
  . /etc/os-release
  if [ "${ID:-}" != ubuntu ] || [ "${VERSION_ID:-}" != "26.04" ] || [ "$(uname -m)" != x86_64 ]; then
    die "this module supports Ubuntu 26.04 on x86_64 only. This node is ${ID:-unknown} ${VERSION_ID:-unknown} on $(uname -m)."
  fi

  local tool
  for tool in curl python3 systemctl; do
    command -v "$tool" >/dev/null || die "$tool is required on the node and was not found."
  done
}

preflight() {
  preflight_base

  getent passwd "$SLURM_USER" >/dev/null || die "the Slurm user $SLURM_USER does not exist."

  # scontrol is not run by this module: with the signing key, it is how the
  # module recognises a node that runs Slurm. Slurm builds put it in /usr/bin,
  # /usr/local/bin (the Juju charms) or /opt/slurm/bin (slurm-factory).
  local not_slurm="so this does not look like a node that runs Slurm. This module installs the Vantage agents on one that already does (for example the Vantage image); it does not install Slurm."
  [ -e "$JWT_KEY_FILE" ] || die "$JWT_KEY_FILE is missing, $not_slurm"
  command -v scontrol >/dev/null || [ -x /usr/bin/scontrol ] || [ -x /usr/local/bin/scontrol ] || [ -x /opt/slurm/bin/scontrol ] \
    || die "scontrol is not installed, $not_slurm"
}

# Trade the cluster's client credentials for a token the artifact CDN accepts.
# The secret goes to Python through the environment, so it never appears in a
# process list, and the token goes to curl through a file for the same reason.
get_token() {
  local token
  token=$(python3 - <<'PY'
import json
import os
import urllib.parse
import urllib.request

body = urllib.parse.urlencode({
    "grant_type": "client_credentials",
    "client_id": os.environ["CLIENT_ID"],
    "client_secret": os.environ["CLIENT_SECRET"],
}).encode()
request = urllib.request.Request(os.environ["OIDC_ISSUER"] + os.environ["TOKEN_PATH"], data=body)
with urllib.request.urlopen(request, timeout=30) as response:
    print(json.load(response)["access_token"])
PY
  ) || die "could not get a token from $OIDC_ISSUER. Check oidc_base_url, client_id and client_secret."
  (umask 077 && printf 'Authorization: Bearer %s\n' "$token" >"$AUTH_HEADER_FILE")
}

# Download one binary and verify it. Takes the binary name, a version or
# "latest", and the module variable that sets that version (for the error
# message). Sets:
#   STAGED         where the verified binary is
#   SHA            its sha256, as the CDN states it
#   NEEDS_INSTALL  1 when /usr/bin holds another build
# The checksum comes from the same CDN, with the same token, so it catches a
# damaged download, not a compromised CDN.
fetch_binary() {
  local name=$1 version=$2 variable=${3:-}
  local url="${ARTIFACTS_URL%/}/binaries/$name/$ARCH/$version/$name"
  local sum="$HERE/$name.sha256" code

  code=$(curl -sS --max-time 60 -H "@$AUTH_HEADER_FILE" -o "$sum" -w '%{http_code}' "$url.sha256") \
    || die "could not reach $ARTIFACTS_URL to fetch the checksum of $name $version."
  case $code in
    200) ;;
    # The CDN answers 403, not 404, for an object it does not have, so both
    # mean this name and version were never published.
    403 | 404) die "the artifact CDN has no $name release $version (HTTP $code). ${variable:+Set $variable to a published release, for example \"latest\" or an exact version, and apply again.}" ;;
    401) die "the artifact CDN refused the cluster's token for $name (HTTP 401). Check client_id and client_secret." ;;
    *) die "could not fetch the checksum of $name $version from $ARTIFACTS_URL (HTTP $code)." ;;
  esac
  SHA=$(awk '{print $1; exit}' "$sum")
  SHA=${SHA#\*}
  [[ $SHA =~ ^[0-9a-f]{64}$ ]] || die "the checksum of $name $version is not a sha256."

  install -d -m 0750 -o root -g root "$STAGING_DIR"
  STAGED="$STAGING_DIR/$name"
  if [ ! -f "$STAGED" ] || [ "$(sha256_of "$STAGED")" != "$SHA" ]; then
    curl -fsS --max-time 300 -H "@$AUTH_HEADER_FILE" -o "$STAGED.part" "$url" \
      || die "could not download $name $version."
    if [ "$(sha256_of "$STAGED.part")" != "$SHA" ]; then
      rm -f "$STAGED.part"
      die "the download of $name $version does not match its checksum."
    fi
    chmod 0755 "$STAGED.part"
    mv "$STAGED.part" "$STAGED"
  fi

  NEEDS_INSTALL=1
  if [ -f "/usr/bin/$name" ] && [ "$(sha256_of "/usr/bin/$name")" = "$SHA" ]; then
    NEEDS_INSTALL=0
  fi
}

# Note, once per binary and before the module first installs it, whether the
# node already had it from the Vantage image. scripts/uninstall.sh reads this:
# it removes a binary, its units, user and data only when the module brought
# them, and otherwise takes back only the module's own settings. An image is
# recognised by its own unit files under /usr/lib/systemd/system or by
# /opt/vantage. A binary some other tool left in /usr/bin without either (an
# earlier release of this module, or v8x on a plain node) counts as the
# module's, since the module manages it from now on.
#
# Takes the binary name and the units its uninstall stops. For an image's
# binary, the units enabled now are noted, so uninstall enables them again.
remember_origin() {
  local name=$1 origin=module unit
  shift
  local file="$STATE_DIR/$name.origin"
  install -d -m 0700 -o root -g root "$STATE_DIR"
  [ -f "$file" ] && return 0
  if [ -e "/usr/bin/$name" ]; then
    for unit in "/usr/lib/systemd/system/$name".*; do
      [ -e "$unit" ] && origin=image
    done
    [ -d /opt/vantage ] && origin=image
  fi
  if [ "$origin" = image ]; then
    for unit in "$@"; do
      if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
        touch "$STATE_DIR/$unit.was-enabled"
      fi
    done
  fi
  echo "$origin" >"$file"
}

# For an image's binary, keep a copy of the settings files the module is about
# to overwrite (the image or v8x may have written them), once, so uninstall can
# put them back. Takes the binary name and the files.
keep_image_settings() {
  local name=$1 f
  shift
  [ "$(cat "$STATE_DIR/$name.origin")" = image ] || return 0
  [ -f "$STATE_DIR/$name.settings" ] && return 0
  for f in "$@"; do
    if [ -e "$f" ]; then
      install -d -m 0700 -o root -g root "$STATE_DIR/backup"
      cp -p --parents "$f" "$STATE_DIR/backup/"
    fi
  done
  printf '%s\n' "$@" >"$STATE_DIR/$name.settings.tmp"
  mv "$STATE_DIR/$name.settings.tmp" "$STATE_DIR/$name.settings"
}

# Disable a unit the Vantage image ships that would start a binary on its own,
# and note it, so scripts/uninstall.sh can enable it again.
disable_image_unit() {
  local unit=$1
  [ -e "/usr/lib/systemd/system/$unit" ] || return 0
  if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
    install -d -m 0700 -o root -g root "$STATE_DIR"
    touch "$STATE_DIR/$unit.was-enabled"
  fi
  systemctl disable --now "$unit"
}

# Start a long-running service, or restart it when something it reads changed.
# A change is noted on the node (RESTART_MARKER, set by the script) as well as
# in CHANGED, so a run that fails between the change and the restart still
# restarts the service on the next run. Then check that the service stays up:
# one that cannot read its settings restarts in a loop, which systemctl start
# alone would report as success.
start_service() {
  local service=$1
  systemctl enable "$service"
  if [ "$CHANGED" = 1 ] || [ -f "${RESTART_MARKER:-/nonexistent}" ]; then
    systemctl restart "$service"
  else
    systemctl start "$service"
  fi
  sleep 3
  if ! systemctl is-active --quiet "$service"; then
    journalctl -u "$service" -n 20 --no-pager >&2 || true
    die "$service did not stay running. Its last log lines are above."
  fi
  rm -f "${RESTART_MARKER:-/nonexistent}"
}

# Record what was installed, one line per binary: name, requested version,
# sha256. The same file and format v8x and the Ansible roles write.
record_lock() {
  local name=$1 version=$2 sha=$3
  local line="$name $version $sha" tmp
  install -d -m 0755 -o root -g root "$(dirname "$LOCK_FILE")"
  touch "$LOCK_FILE"
  if grep -qxF "$line" "$LOCK_FILE"; then
    return 0
  fi
  tmp=$(mktemp "$LOCK_FILE.XXXXXX")
  { grep -v "^$name " "$LOCK_FILE" || true; echo "$line"; } >"$tmp"
  chmod 0644 "$tmp"
  mv "$tmp" "$LOCK_FILE"
}

# Copy a file into place only when its content, mode or owner differ, and note
# the change. Takes: source, destination, mode, owner, group.
install_file() {
  local src=$1 dest=$2 mode=$3 owner=$4 group=$5
  if [ -f "$dest" ] && cmp -s "$src" "$dest" \
    && [ "$(stat -c '%a %U %G' "$dest")" = "${mode#0} $owner $group" ]; then
    return 0
  fi
  install -D -m "$mode" -o "$owner" -g "$group" "$src" "$dest"
  mark_changed
}

# Note that the service the script manages must restart. See start_service.
mark_changed() {
  CHANGED=1
  if [ -n "${RESTART_MARKER:-}" ]; then
    install -d -m 0700 -o root -g root "$(dirname "$RESTART_MARKER")"
    touch "$RESTART_MARKER"
  fi
}

# Keep the agents' copies of the Slurm token signing key in step with Slurm's.
#
# slurmctld wants its key readable by SlurmUser alone, so each agent that signs
# its own tokens gets a copy its own group can read. A copy made once goes stale
# the day the site rotates the key: Slurm then rejects every token the agent
# signs, and nothing here would notice, because Terraform reruns a component
# only when its inputs change and the key on the node is not one of them.
#
# So a path unit watches Slurm's key and a oneshot service re-copies it, and the
# same service runs once at boot for a key replaced while nothing was watching. The
# agents read their copy whenever they sign, so a rotation reaches them within
# minutes and needs no restart. It refreshes the copies the installers made and
# never creates one. Idempotent, and installed by every component that holds a
# copy.
install_key_sync() {
  local script=/usr/local/sbin/vantage-agents-jwt-key-sync
  cat >"$HERE/jwt-key-sync.sh" <<SYNC
#!/bin/sh
# Managed by Terraform (module terraform-vantage-agents).
# Copy Slurm's token signing key to each agent that signs its own tokens. A
# copy is replaced in one step, so an agent never reads a half-written key.
set -eu
src='$JWT_KEY_FILE'
[ -s "\$src" ] || { echo "\$src is missing or empty" >&2; exit 1; }
sync_copy() {
  dest=\$1
  group=\$2
  # Refresh a copy, never create one. The installer gives an agent its copy
  # when it sets the agent up to sign; an agent with a directory and a group
  # but no copy (one that reads a minted token, or whose upgrade was refused)
  # was never given the key, and a rotation must not be what hands it over.
  [ -f "\$dest" ] || return 0
  getent group "\$group" >/dev/null || return 0
  if [ -f "\$dest" ] && cmp -s "\$src" "\$dest" \\
    && [ "\$(stat -c '%a %U %G' "\$dest")" = "640 root \$group" ]; then
    return 0
  fi
  tmp=\$(mktemp "\$dest.XXXXXX")
  install -m 0640 -o root -g "\$group" "\$src" "\$tmp"
  mv "\$tmp" "\$dest"
  echo "updated \$dest"
}
sync_copy '$RECONCILER_KEY_COPY' slurm-accounts-reconciler
sync_copy '$VREF_KEY_COPY' vref-agent
SYNC
  cat >"$HERE/jwt-key-sync.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Copy the Slurm token signing key to the Vantage agents that sign with it
# Once at boot as well as on every change the path unit sees. A path unit only
# reports changes made while it is watching, so a key replaced while the node
# was down, or before the watcher started, would otherwise never be copied.
# After the watcher, so a change between this run and the watcher starting is
# still caught by one of the two.
After=vantage-agents-jwt-key-sync.path
Wants=vantage-agents-jwt-key-sync.path

[Service]
Type=oneshot
ExecStart=$script

[Install]
WantedBy=multi-user.target
UNIT
  cat >"$HERE/jwt-key-sync.path" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Watch the Slurm token signing key for the Vantage agents

[Path]
PathChanged=$JWT_KEY_FILE
Unit=vantage-agents-jwt-key-sync.service

[Install]
WantedBy=multi-user.target
UNIT
  install_file "$HERE/jwt-key-sync.sh" "$script" 0750 root root
  install_file "$HERE/jwt-key-sync.service" /etc/systemd/system/vantage-agents-jwt-key-sync.service 0644 root root
  install_file "$HERE/jwt-key-sync.path" /etc/systemd/system/vantage-agents-jwt-key-sync.path 0644 root root
  systemctl daemon-reload
  systemctl enable --now vantage-agents-jwt-key-sync.path
  # Enabled, not started: it is a oneshot the path unit and the boot start, and
  # the copies are current now, because the installer just made them.
  systemctl enable vantage-agents-jwt-key-sync.service
}

# ---- Packages, noted so uninstall removes only what the module brought ----------
# apt-get, unlike apt, does not wait for the dpkg lock, which unattended
# upgrades often hold on a node that has just booted.
APT_WAIT="-o DPkg::Lock::Timeout=600"

installed_packages() {
  dpkg-query -W -f='${Package}\t${Status}\n' | awk -F'\t' '$2 == "install ok installed" {print $1}' | sort
}

# Install packages for one component, noting first (once) what the node had,
# so scripts/uninstall.sh (purge_noted) removes only the packages this
# component brought and their dependencies. Takes the component's state
# directory, then the packages.
apt_install_noted() {
  local state=$1 pkg missing=""
  shift
  install -d -m 0700 -o root -g root "$state"
  if [ ! -f "$state/packages" ]; then
    for pkg in "$@"; do
      dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing="$missing $pkg"
    done
    installed_packages >"$state/dpkg.before"
    # Written last: it marks the record as complete.
    echo "${missing# }" >"$state/packages"
  fi
  missing=""
  for pkg in "$@"; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing="$missing $pkg"
  done
  [ -n "$missing" ] || return 0
  say "installing$missing"
  export DEBIAN_FRONTEND=noninteractive
  install_notes_before "$state"
  # shellcheck disable=SC2086 # one word per option and package
  apt-get $APT_WAIT update -qq
  # shellcheck disable=SC2086
  apt-get $APT_WAIT install -y -qq --no-install-recommends $missing
  install_notes_after "$state"
  mark_changed
}

# ---- What a package install added ------------------------------------------------
# The packages, and the system users and groups their own scripts created
# (grafana, influxdb, prometheus, statd, _rpc: Debian never deletes those on
# purge), noted around each install; the machine-wide lock makes the
# difference exact. scripts/uninstall.sh removes exactly these, unless another
# component still claims a user. A run that fails half way keeps its baseline,
# so the next run still notes what the failed one added.
install_notes_before() {
  local state=$1
  [ -f "$state/.users.before" ] || getent passwd | cut -d: -f1 | sort >"$state/.users.before"
  [ -f "$state/.groups.before" ] || getent group | cut -d: -f1 | sort >"$state/.groups.before"
  [ -f "$state/.dpkg.before-run" ] || installed_packages >"$state/.dpkg.before-run"
}

install_notes_after() {
  local state=$1 f
  getent passwd | cut -d: -f1 | sort | comm -13 "$state/.users.before" - >>"$state/pkg-users"
  getent group | cut -d: -f1 | sort | comm -13 "$state/.groups.before" - >>"$state/pkg-groups"
  installed_packages | comm -13 "$state/.dpkg.before-run" - >>"$state/dpkg.added"
  for f in pkg-users pkg-groups dpkg.added; do
    sort -u -o "$state/$f" "$state/$f"
  done
  rm -f "$state/.users.before" "$state/.groups.before" "$state/.dpkg.before-run"
}

# Whether a component other than the one in state noted the user.
claimed_elsewhere() {
  local name=$1 state=$2
  grep -rlxF --include=users --include=pkg-users -- "$name" "$STATE_DIR" 2>/dev/null \
    | grep -vxF -e "$state/users" -e "$state/pkg-users" | grep -q .
}

# Share users another component of the module made (node-exporter and
# Prometheus both run as prometheus): the last component removed takes them.
claim_users() {
  local state=$1 name
  shift
  for name in "$@"; do
    if id -u "$name" >/dev/null 2>&1 && claimed_elsewhere "$name" "$state"; then
      grep -qxF -- "$name" "$state/pkg-users" 2>/dev/null || echo "$name" >>"$state/pkg-users"
    fi
  done
}

# Download a file and check its sha256 against a pinned value. Takes the URL,
# the sha256 and the destination; a destination that already matches is kept.
fetch_pinned() {
  local url=$1 sha=$2 dest=$3
  if [ -f "$dest" ] && [ "$(sha256_of "$dest")" = "$sha" ]; then
    return 0
  fi
  install -d -m 0750 -o root -g root "$(dirname "$dest")"
  curl -fsSL --retry 3 --max-time 600 -o "$dest.part" "$url" || die "could not download $url."
  if [ "$(sha256_of "$dest.part")" != "$sha" ]; then
    rm -f "$dest.part"
    die "the download of $url does not match its pinned checksum."
  fi
  mv "$dest.part" "$dest"
}

# Wait until a service answers on url, up to a minute. One that crashed (or
# keeps restarting) is reported at once, with its last log lines.
# Waits for a unit to answer on url, for up to $3 seconds (300 by default).
# A unit that fails or restarts ends the wait at once, so the limit only
# matters while it is still starting: Grafana's first start migrates its
# database, which takes minutes on a small or busy machine.
wait_http() {
  local url=$1 unit=$2 limit=${3:-300} start restarts
  start=$SECONDS
  while :; do
    curl -fsS -o /dev/null --max-time 5 "$url" 2>/dev/null && return 0
    restarts=$(systemctl show -p NRestarts --value "$unit" 2>/dev/null || echo 0)
    if systemctl is-failed --quiet "$unit" || [ "${restarts:-0}" -gt 0 ]; then
      journalctl -u "$unit" -n 15 --no-pager -o cat >&2 || true
      die "$unit stopped instead of serving $url. Its last log lines are above."
    fi
    [ $((SECONDS - start)) -lt "$limit" ] || break
    sleep 2
  done
  journalctl -u "$unit" -n 15 --no-pager -o cat >&2 || true
  die "$unit did not answer on $url within $limit seconds. Its last log lines are above."
}

# Create a system user for a service, once, noting that the module made it.
# Takes the component's state directory and the user name.
system_user_noted() {
  local state=$1 name=$2
  install -d -m 0700 -o root -g root "$state"
  if ! id -u "$name" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "$name"
    echo "$name" >>"$state/users"
  elif claimed_elsewhere "$name" "$state"; then
    grep -qxF -- "$name" "$state/users" 2>/dev/null || echo "$name" >>"$state/users"
  fi
}

# Write a systemd unit (or any root file) from the staging directory and note
# it for uninstall. Takes the component's state directory, the source and the
# destination.
unit_noted() {
  local state=$1 src=$2 dest=$3
  install_file "$src" "$dest" 0644 root root
  install -d -m 0700 -o root -g root "$state"
  grep -qxF "$dest" "$state/files" 2>/dev/null || echo "$dest" >>"$state/files"
}

# The address this machine is reached at from the others, for a service that
# must not listen on every interface: the one with the default route.
routable_address() {
  ip -o route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n1
}

# Where a daemon reads slurm.conf: SLURM_CONF in its unit or its environment
# files, else the usual places.
slurm_conf_of() {
  local unit=$1 conf="" file
  conf=$(systemctl show -p Environment --value "$unit" | tr ' ' '\n' | sed -n 's/^SLURM_CONF=//p' | tail -n1)
  if [ -z "$conf" ]; then
    # Listed one per line as "/etc/default/slurmctld (ignore_errors=yes)".
    for file in $(systemctl show -p EnvironmentFiles --value "$unit" | grep -oE '(^| )/[^ ]+' | tr -d ' '); do
      [ -r "$file" ] || continue
      conf=$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\?SLURM_CONF=["'\'']\?\([^"'\'' ]*\).*/\2/p' "$file" | tail -n1)
      [ -n "$conf" ] && break
    done
  fi
  if [ -z "$conf" ]; then
    for file in /etc/slurm/slurm.conf /etc/slurm-llnl/slurm.conf /usr/local/etc/slurm.conf /opt/slurm/etc/slurm.conf; do
      [ -f "$file" ] && { conf=$file; break; }
    done
  fi
  echo "${conf:-/etc/slurm/slurm.conf}"
}

# A Slurm client command (squeue, scontrol): on PATH, or where Slurm builds
# put it (/usr/local/bin is the Juju charms' wrapper, /opt/slurm/bin
# slurm-factory's). Empty when there is none.
slurm_command() {
  local name=$1 dir
  command -v "$name" 2>/dev/null && return 0
  for dir in /usr/local/bin /usr/bin /opt/slurm/bin; do
    [ -x "$dir/$name" ] && { echo "$dir/$name"; return 0; }
  done
  return 0
}

# Vector, pinned and checked, under /opt/vector. Takes the file the component
# notes its paths in.
install_vector() {
  local files=$1 tarball="$STAGING_DIR/vector-$VECTOR_VERSION.tar.gz"
  fetch_pinned "$VECTOR_URL" "$VECTOR_SHA256" "$tarball"
  if [ ! -x /opt/vector/bin/vector ] || [ "$(cat /opt/vector/.version 2>/dev/null)" != "$VECTOR_VERSION" ]; then
    rm -rf /opt/vector.new
    install -d -m 0755 /opt/vector.new
    tar -xzf "$tarball" -C /opt/vector.new --strip-components=2
    echo "$VECTOR_VERSION" >/opt/vector.new/.version
    rm -rf /opt/vector
    mv /opt/vector.new /opt/vector
    mark_changed
  fi
  local p
  for p in /opt/vector "$tarball"; do
    grep -qxF "$p" "$files" 2>/dev/null || echo "$p" >>"$files"
  done
}
