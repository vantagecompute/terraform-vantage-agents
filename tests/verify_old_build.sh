#!/bin/bash
# Check that an apply the module refused left a token-only vref-agent as it was.
# Test use only. Run as root on the VM, after stage_old_build.sh and a failed
# apply pinned to that build.
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}

check "the settings and the token are byte for byte what they were" sha256sum -c /root/vref-agent-before.sha256
check "the settings still name the token file" grep -q '^VREF_AGENT_SLURM_TOKEN_FILE=' /etc/vantage/vref-agent/env
check "the settings name no key file" bash -c '! grep -q KEY_FILE /etc/vantage/vref-agent/env'
check "the token timer is still enabled" systemctl is-enabled vref-agent-slurm-token.timer
check "the token script is still there" test -x /usr/local/sbin/vref-agent-slurm-token

# The agent that was refused holds no signing key, and a key rotation must not
# hand it one: the sync refreshes copies, it never creates them.
rotated=$(mktemp /etc/slurm/.jwt_hs256.key.XXXXXX)
head -c 32 /dev/urandom >"$rotated"
chown slurm:slurm "$rotated"
chmod 0600 "$rotated"
mv "$rotated" /etc/slurm/jwt_hs256.key
synced=1
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if cmp -s /etc/slurm/jwt_hs256.key /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key; then
    synced=0
    break
  fi
  sleep 1
done
check "the rotated key reached the reconciler, which signs with it" test "$synced" -eq 0
check "the rotated key was not given to the token-only vref-agent" test ! -e /etc/vantage/vref-agent/jwt_hs256.key

exit "$fail"
