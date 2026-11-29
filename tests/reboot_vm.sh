#!/bin/bash
# Reboot the test VM and return once it is up in a new boot. Test use only.
# Usage: tests/reboot_vm.sh <user> <host> <port> <private-key-file>
#
# A connection alone does not prove the reboot happened: on a slow shutdown SSH
# can still answer from the old boot. So this waits for a new boot ID.
#
# Bounded by the wall clock, not by a count of sleeps: every SSH call runs under
# timeout(1), because ConnectTimeout bounds only the connection and a session
# that stalls after connecting would otherwise stop the loop altogether.
set -euo pipefail
user=$1 host=$2 port=$3 key=$4
deadline=$((SECONDS + 300))
ssh_vm() {
  timeout 15 ssh -p "$port" -i "$key" -o ConnectTimeout=5 -o BatchMode=yes \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=2 "$user@$host" "$@"
}

before=$(ssh_vm cat /proc/sys/kernel/random/boot_id)
ssh_vm 'sudo systemctl reboot' || true
while [ "$SECONDS" -lt "$deadline" ]; do
  now=$(ssh_vm cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)
  if [ -n "$now" ] && [ "$now" != "$before" ]; then
    echo "the VM is up in a new boot"
    exit 0
  fi
  sleep 5
done
echo "the VM did not come back in a new boot within five minutes" >&2
exit 1
