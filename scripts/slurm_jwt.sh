#!/bin/bash
# Make Slurm accept Vantage user tokens on one machine that runs slurmctld,
# slurmdbd or both: the realm's keys in a jwks file, and jwks= plus
# userclaimfield=preferred_username in AuthAltParameters. Without this, Slurm
# answers every request that comes through the tunnel with HTTP 511.
#
# slurm_jwt.py does the work and keeps its notes under $STATE_DIR/slurm-jwt,
# where scripts/uninstall.sh and the hourly refresh find it.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

SJ_STATE="$STATE_DIR/slurm-jwt"
REFRESH=vantage-slurm-jwks-refresh

preflight_base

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

targets=()
for unit in slurmctld slurmdbd; do
  systemctl cat "$unit.service" >/dev/null 2>&1 || continue
  conf=$(slurm_conf_of "$unit.service")
  # slurmdbd reads slurmdbd.conf from the directory of slurm.conf.
  [ "$unit" = slurmdbd ] && conf="$(dirname "$conf")/slurmdbd.conf"
  if [ ! -f "$conf" ]; then
    # A package or image may ship a unit for a daemon that runs elsewhere.
    if systemctl is-enabled --quiet "$unit.service" 2>/dev/null || systemctl is-active --quiet "$unit.service"; then
      die "$unit runs here, but its configuration $conf is missing."
    fi
    say "$unit is installed here but not used (no $conf); leaving it out"
    continue
  fi
  targets+=("$unit=$conf")
done
[ ${#targets[@]} -gt 0 ] \
  || die "neither slurmctld nor slurmdbd is installed on $(hostname). List the machines that run them in slurm_jwt_hosts."

install -d -m 0700 -o root -g root "$SJ_STATE"
install_file "$HERE/slurm_jwt.py" "$SJ_STATE/slurm_jwt.py" 0700 root root

python3 -I "$SJ_STATE/slurm_jwt.py" apply --state "$SJ_STATE" --url "$JWKS_URL" "${targets[@]}"

# The realm's keys, checked every hour: a key Keycloak adds is in place before
# it signs anything, and a daemon restarts only when the keys change.
cat >"$HERE/$REFRESH.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Refresh the Vantage realm keys Slurm checks user tokens with
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# The module's lock: never at the same time as an apply or a destroy.
ExecStart=/usr/bin/flock /run/terraform-vantage-agents.lock /usr/bin/python3 -I $SJ_STATE/slurm_jwt.py refresh --state $SJ_STATE
UNIT
cat >"$HERE/$REFRESH.timer" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Refresh the Vantage realm keys Slurm checks user tokens with, hourly

[Timer]
OnBootSec=5min
OnUnitActiveSec=1h
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
UNIT
install_file "$HERE/$REFRESH.service" "/etc/systemd/system/$REFRESH.service" 0644 root root
install_file "$HERE/$REFRESH.timer" "/etc/systemd/system/$REFRESH.timer" 0644 root root
systemctl daemon-reload
systemctl enable --now "$REFRESH.timer"
say "the realm keys are refreshed hourly ($REFRESH.timer)"
