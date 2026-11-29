#!/bin/bash
# Check what the module left on the node. Test use only. Run as root:
#   ssh user@vm 'sudo bash -s' < tests/verify.sh
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
# shellcheck disable=SC2317,SC2329  # called through check(); the code differs by shellcheck version
mode_owner() { [ "$(stat -c '%a %U' "$1")" = "$2 $3" ]; }
# shellcheck disable=SC2317,SC2329  # called through check()
group_is() { [ "$(stat -c '%G' "$1")" = "$2" ]; }

check "reconciler env is 0600 root" mode_owner /etc/vantage/slurm-accounts-reconciler/env 600 root
check "vref-agent env is 0600 root" mode_owner /etc/vantage/vref-agent/env 600 root
check "presence agent env is 0600 root" mode_owner /etc/vantage/cluster-presence-agent/env 600 root
check "reconciler key copy is 0640 root" mode_owner /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key 640 root
check "vref-agent key copy is 0640 root" mode_owner /etc/vantage/vref-agent/jwt_hs256.key 640 root
check "vref-agent key copy belongs to the vref-agent group" group_is /etc/vantage/vref-agent/jwt_hs256.key vref-agent
check "vref-agent signs with its key copy" grep -qxF 'VREF_AGENT_SLURM_TOKEN_KEY_FILE="/etc/vantage/vref-agent/jwt_hs256.key"' /etc/vantage/vref-agent/env
check "vref-agent signs for the Slurm user" grep -qxF 'VREF_AGENT_SLURM_USER="slurm"' /etc/vantage/vref-agent/env
check "vref-agent is handed no token file" bash -c '! grep -q VREF_AGENT_SLURM_TOKEN_FILE /etc/vantage/vref-agent/env'
for retired in /etc/systemd/system/vref-agent-slurm-token.timer /etc/systemd/system/vref-agent-slurm-token.service /usr/local/sbin/vref-agent-slurm-token /etc/vantage/vref-agent/slurm.token; do
  check "the retired $retired is gone" test ! -e "$retired"
done

# The test secret is: a "quoted" \ it's secret
check "the secret is escaped for systemd" \
  grep -qxF 'VREF_AGENT_CLIENT_SECRET="a \"quoted\" \\ it'"'"'s secret"' /etc/vantage/vref-agent/env

# One assignment a line: a value is quoted text in which every quote and
# backslash is escaped, so two settings joined on a line do not pass as one.
for f in /etc/vantage/slurm-accounts-reconciler/env /etc/vantage/vref-agent/env /etc/vantage/cluster-presence-agent/env; do
  check "every line of $f is a comment or KEY=\"value\"" \
    bash -c "! grep -qvE '^(#.*|[A-Z][A-Z0-9_]*=\"([^\"\\\\]|\\\\.)*\")\$' $f"
done
check "first setting of the reconciler env is on its own line" bash -c "sed -n 2p /etc/vantage/slurm-accounts-reconciler/env | grep -q '^SLURM_ACCOUNTS_RECONCILER_LDAP_URI='"
check "first setting of the vref-agent env is on its own line" bash -c "sed -n 2p /etc/vantage/vref-agent/env | grep -q '^VREF_AGENT_API_URL='"
check "first setting of the presence env is on its own line" bash -c "sed -n 2p /etc/vantage/cluster-presence-agent/env | grep -q '^CLUSTER_PRESENCE_AGENT_OIDC_DOMAIN='"

# The test sets neither slurmrestd_url nor slurmrestd_tls_ca_file, so both
# agents get the module's defaults: slurmrestd on loopback, and no CA bundle.
check "vref-agent reads the default loopback slurmrestd" grep -qxF 'VREF_AGENT_SLURMRESTD_URL="http://127.0.0.1:6820"' /etc/vantage/vref-agent/env
check "the reconciler reads the default loopback slurmrestd" grep -qxF 'SLURM_ACCOUNTS_RECONCILER_SLURM_REST_URL="http://127.0.0.1:6820"' /etc/vantage/slurm-accounts-reconciler/env
check "vref-agent is given no CA bundle by default" bash -c '! grep -q TLS_CA_FILE /etc/vantage/vref-agent/env'
check "the reconciler is given no CA bundle by default" bash -c '! grep -q TLS_CA_FILE /etc/vantage/slurm-accounts-reconciler/env'

# The test pins nothing, so every binary follows the default release track.
for name in slurm-accounts-reconciler vref-agent cluster-presence-agent; do
  check "$name follows the 0.1 track" grep -Eq "^$name 0[.]1 [0-9a-f]{64}\$" /etc/vantage/artifacts.lock
done

for unit in slurm-accounts-reconciler.service vref-agent.timer vref-agent.path cluster-presence-agent.timer; do
  check "$unit is enabled" systemctl is-enabled "$unit"
done
check "the reconciler is running" systemctl is-active slurm-accounts-reconciler.service
check "the key sync path unit is enabled" systemctl is-enabled vantage-agents-jwt-key-sync.path
check "the key sync path unit is watching" systemctl is-active vantage-agents-jwt-key-sync.path
check "the key sync also runs at boot" systemctl is-enabled vantage-agents-jwt-key-sync.service

# Rotate Slurm's key the way a site does, by replacing the file, and expect both
# agents' copies to follow without anything being applied again.
rotated=$(mktemp /etc/slurm/.jwt_hs256.key.XXXXXX)
head -c 32 /dev/urandom >"$rotated"
chown slurm:slurm "$rotated"
chmod 0600 "$rotated"
mv "$rotated" /etc/slurm/jwt_hs256.key
synced=1
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if cmp -s /etc/slurm/jwt_hs256.key /etc/vantage/vref-agent/jwt_hs256.key \
    && cmp -s /etc/slurm/jwt_hs256.key /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key; then
    synced=0
    break
  fi
  sleep 1
done
check "a rotated Slurm key reaches both agents' copies" test "$synced" -eq 0
check "the rotated vref-agent key copy is still 0640 root" mode_owner /etc/vantage/vref-agent/jwt_hs256.key 640 root
check "the rotated vref-agent key copy still belongs to vref-agent" group_is /etc/vantage/vref-agent/jwt_hs256.key vref-agent
check "the rotated reconciler key copy still belongs to its group" group_is /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key slurm-accounts-reconciler

check "no staging directory is left behind" bash -c '! ls -d /tmp/vantage-agents-* 2>/dev/null | grep -q .'

exit "$fail"
