#!/bin/bash
# The Slurm settings the monitoring needs, on a machine that runs slurmctld:
# metrics for Prometheus, the job output relay for the log collectors, and job
# profiling into InfluxDB (settings.json, rendered by Terraform, lists them).
# slurm_settings.py edits the files, notes what was there for destroy, and
# restarts slurmctld then runs scontrol reconfigure so every node follows.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

SS_STATE="$STATE_DIR/slurm-settings"

preflight_base
systemctl cat slurmctld.service >/dev/null 2>&1 \
  || die "slurmctld is not installed on $(hostname). cluster_hosts.slurmctld must list the machines that run it."
CONF=$(slurm_conf_of slurmctld.service)
[ -f "$CONF" ] || die "slurmctld's configuration $CONF is missing on $(hostname)."

scontrol=$(slurm_command scontrol)
if grep -q RelayIOPlugin "$HERE/settings.json"; then
  version=$("${scontrol:-false}" -V 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)
  if [ -z "$version" ] || [ "$(printf '%s\n%s\n' 26.11 "$version" | sort -V | head -n1)" != 26.11 ]; then
    die "collect_job_logs needs Slurm 26.11 or newer (its relay_io plugin); this cluster runs ${version:-an unknown version}. Set collect_job_logs = false."
  fi
  ser=$(sed -n 's/^[[:space:]]*[Ss]erializer[Pp]lugins[[:space:]]*=[[:space:]]*//p' "$CONF" | tail -n1)
  if [ -n "$ser" ] && ! grep -q 'serializer/json' <<<"$ser"; then
    die "SerializerPlugins=$ser leaves out serializer/json, and Slurm's relay then sends nothing. Add serializer/json, or set collect_job_logs = false."
  fi
fi

# Every plugin the settings name must be in Slurm's plugin directory:
# slurmctld exits at start on one it cannot open. Ubuntu's Slurm ships
# acct_gather_profile/influxdb apart, in slurm-wlm-influxdb-plugin.
plugin_dirs() {
  local dirs
  dirs=$({
    sed -n 's/^[[:space:]]*[Pp]lugin[Dd]ir[[:space:]]*=[[:space:]]*//p' "$CONF" | tail -n1
    "${scontrol:-false}" show config 2>/dev/null | sed -n 's/^PluginDir[[:space:]]*=[[:space:]]*//p'
  } | tr ':' '\n')
  # Neither says: where Slurm builds and packages put them.
  [ -n "$dirs" ] || dirs=$(printf '%s\n' /usr/lib/x86_64-linux-gnu/slurm-wlm /usr/lib/aarch64-linux-gnu/slurm-wlm \
    /usr/lib64/slurm /usr/lib/slurm /usr/local/lib/slurm /opt/slurm/lib/slurm)
  awk 'NF && !seen[$0]++' <<<"$dirs" | while IFS= read -r d; do
    [ -d "$d" ] && echo "$d"
  done
  return 0
}
dirs=$(plugin_dirs)
if [ -z "$dirs" ]; then
  say "could not find Slurm's plugin directory; the plugins the settings name are not checked"
else
  for plugin in $(python3 -I -c 'import json, sys
for s in json.load(open(sys.argv[1])):
    if s["key"] in ("MetricsType", "AcctGatherProfileType", "RelayIOPlugin"):
        print(s["value"])' "$HERE/settings.json"); do
    so="${plugin//\//_}.so"
    found=0
    while IFS= read -r d; do
      [ -e "$d/$so" ] && found=1
    done <<<"$dirs"
    [ "$found" = 1 ] && continue
    case $plugin in
      acct_gather_profile/*) hint="On Ubuntu's Slurm, install slurm-wlm-influxdb-plugin. Or set job_profiling = false." ;;
      relay_io/*) hint="Set collect_job_logs = false." ;;
      *) hint="" ;;
    esac
    die "Slurm on $(hostname) has no $plugin plugin ($so is not in $(paste -sd' ' <<<"$dirs")), and slurmctld would not start with it. $hint"
  done
fi

install -d -m 0700 -o root -g root "$SS_STATE"
install_file "$HERE/slurm_jwt.py" "$SS_STATE/slurm_jwt.py" 0700 root root
install_file "$HERE/slurm_settings.py" "$SS_STATE/slurm_settings.py" 0700 root root
python3 -I "$SS_STATE/slurm_settings.py" apply --state "$SS_STATE" --conf "$CONF" --settings "$HERE/settings.json"
