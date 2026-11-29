#!/bin/bash
# Check that a boot refreshed the agents' key copies after a rotation the
# watcher never saw. Test use only. Run as root on the VM, after
# miss_rotation.sh and a reboot.
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
# shellcheck disable=SC2317,SC2329  # called through check()
is_rotated_key() { [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$(cat /root/rotated-key.sha256)" ]; }
# shellcheck disable=SC2317,SC2329  # called through check()
mode_owner_group() { [ "$(stat -c '%a %U %G' "$1")" = "$2" ]; }

# shellcheck disable=SC2317,SC2329  # called through check()
boot_sync_succeeded() {
  [ "$(systemctl show -p Result --value vantage-agents-jwt-key-sync.service)" = success ] \
    && [ -n "$(systemctl show -p ExecMainExitTimestamp --value vantage-agents-jwt-key-sync.service)" ]
}

# The boot sync is a oneshot started with multi-user.target; give it a moment.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  cmp -s /etc/slurm/jwt_hs256.key /etc/vantage/vref-agent/jwt_hs256.key && break
  sleep 1
done

check "Slurm's key is still the one rotated before the reboot" is_rotated_key /etc/slurm/jwt_hs256.key
check "the boot refreshed vref-agent's copy" is_rotated_key /etc/vantage/vref-agent/jwt_hs256.key
check "the boot refreshed the reconciler's copy" is_rotated_key /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key
check "vref-agent's copy kept its mode and group" mode_owner_group /etc/vantage/vref-agent/jwt_hs256.key "640 root vref-agent"
check "the reconciler's copy kept its mode and group" mode_owner_group /etc/vantage/slurm-accounts-reconciler/jwt_hs256.key "640 root slurm-accounts-reconciler"
check "the boot sync ran and succeeded" boot_sync_succeeded
check "the watcher is running again" systemctl is-active vantage-agents-jwt-key-sync.path

exit "$fail"
