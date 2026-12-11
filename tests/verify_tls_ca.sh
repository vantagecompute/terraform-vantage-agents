#!/bin/bash
# Check what an apply with an https slurmrestd and a private CA bundle left on
# the node. Test use only. Run as root on the VM, after such an apply.
#
# The stub agents read nothing, so this proves what the module is responsible
# for: both agents are told where the bundle is, and each can read it as the
# user its service runs as. That the agent then trusts it is vref's own test.
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
ca=/etc/slurm/tls-ca.crt

check "vref-agent reads an https slurmrestd" grep -qxF 'VREF_AGENT_SLURMRESTD_URL="https://127.0.0.1:6820"' /etc/vantage/vref-agent/env
check "vref-agent is told where the CA bundle is" grep -qxF "VREF_AGENT_SLURMRESTD_TLS_CA_FILE=\"$ca\"" /etc/vantage/vref-agent/env
check "the reconciler is told where the CA bundle is" grep -qxF "SLURM_ACCOUNTS_RECONCILER_SLURM_REST_TLS_CA_FILE=\"$ca\"" /etc/vantage/slurm-accounts-reconciler/env
check "vref-agent's service user can read the bundle" runuser -u vref-agent -- test -r "$ca"
check "the reconciler's service user can read the bundle" runuser -u slurm-accounts-reconciler -- test -r "$ca"
check "the auth proxy verifies slurmrestd against the bundle" grep -qxF "      cafile: \"$ca\"" /etc/vantage/vantage-auth-proxy/proxy.yaml
check "the auth proxy reaches the https slurmrestd" grep -qxF '      target: "https://127.0.0.1:6820"' /etc/vantage/vantage-auth-proxy/proxy.yaml
check "the auth proxy's service user can read the bundle" runuser -u vantage-auth-proxy -- test -r "$ca"
check "a change to the bundle restarts the auth proxy" systemctl is-active vantage-auth-proxy-slurm-ca.path
check "the bundle watch starts at boot" systemctl is-enabled vantage-auth-proxy-slurm-ca.path
for f in /etc/vantage/slurm-accounts-reconciler/env /etc/vantage/vref-agent/env; do
  check "every line of $f is still a comment or KEY=\"value\"" \
    bash -c "! grep -qvE '^(#.*|[A-Z][A-Z0-9_]*=\"([^\"\\\\]|\\\\.)*\")\$' $f"
done

exit "$fail"
