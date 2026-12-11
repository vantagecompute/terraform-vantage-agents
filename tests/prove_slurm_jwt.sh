#!/bin/bash
# Checks, on the VM that tests/prepare_slurm.sh set up, whether Slurm takes a
# Vantage user token by every path the tunnel uses. Test use only; as root:
#   prove_slurm_jwt.sh keys NAME...           publish these realm keys (the stub's certs endpoint)
#   prove_slurm_jwt.sh accept|reject NAME     a token signed with NAME is taken, or refused, by:
#        slurmctld (squeue), slurmdbd (sacctmgr), and slurmrestd as the auth proxy calls it
#        (/slurm/.../partitions and /slurmdb/.../clusters with X-SLURM-USER-TOKEN)
#   prove_slurm_jwt.sh forged                 a token that names a published key but is signed with
#                                             another is refused everywhere
#   prove_slurm_jwt.sh restored               Slurm's files are as before the module, and its own
#                                             pieces are gone
set -uo pipefail
HERE=$(dirname "$0")
KEYS=/root/proof
API=http://127.0.0.1:6820
USER_NAME=alice

token() {
  python3 -I "$HERE/proof_keys.py" token "$KEYS" "$@"
}

# Each check prints one line and returns 0 when the token was taken.
check_all() {
  local t=$1 taken=0 code
  if SLURM_JWT=$t squeue -h >/dev/null 2>&1; then echo "  slurmctld  squeue                          taken"; taken=$((taken + 1)); else echo "  slurmctld  squeue                          refused"; fi
  if SLURM_JWT=$t sacctmgr -n show cluster format=cluster >/dev/null 2>&1; then echo "  slurmdbd   sacctmgr show cluster           taken"; taken=$((taken + 1)); else echo "  slurmdbd   sacctmgr show cluster           refused"; fi
  for path in /slurm/v0.0.44/partitions /slurmdb/v0.0.44/clusters; do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-SLURM-USER-TOKEN: $t" "$API$path")
    printf '  slurmrestd %-32s HTTP %s\n' "$path" "$code"
    [ "$code" = 200 ] && taken=$((taken + 1))
  done
  return $((4 - taken))
}

case ${1:-} in
  keys)
    shift
    install -d -m 0700 "$KEYS"
    python3 -I "$HERE/proof_keys.py" keys "$KEYS" "$@" >/var/lib/stub-cdn/jwks.json.tmp
    mv /var/lib/stub-cdn/jwks.json.tmp /var/lib/stub-cdn/jwks.json
    echo "the realm publishes: $*"
    ;;
  accept)
    echo "a token for $USER_NAME signed with $2 must be taken everywhere:"
    check_all "$(token "$2" "$USER_NAME")"
    rc=$?
    [ $rc -eq 0 ] || { echo "FAIL: refused by $rc of 4" >&2; exit 1; }
    echo "PASS"
    ;;
  reject)
    echo "a token for $USER_NAME signed with $2 must be refused everywhere:"
    check_all "$(token "$2" "$USER_NAME")"
    rc=$?
    [ $rc -eq 4 ] || { echo "FAIL: taken by $((4 - rc)) of 4" >&2; exit 1; }
    echo "PASS"
    ;;
  forged)
    install -d -m 0700 "$KEYS"
    python3 -I "$HERE/proof_keys.py" keys "$KEYS" rogue >/dev/null
    echo "a token naming key $2 but signed with an unpublished key must be refused everywhere:"
    check_all "$(token rogue "$USER_NAME" "$2")"
    rc=$?
    [ $rc -eq 4 ] || { echo "FAIL: taken by $((4 - rc)) of 4" >&2; exit 1; }
    echo "PASS"
    ;;
  restored)
    fail=0
    for f in slurm.conf slurm.conf.site slurmdbd.conf; do
      if cmp -s "/root/slurm-before/$f" "/etc/slurm/$f"; then echo "  /etc/slurm/$f is as before"; else echo "  /etc/slurm/$f differs:"; diff "/root/slurm-before/$f" "/etc/slurm/$f"; fail=1; fi
    done
    for f in /etc/slurm/jwks.json /var/lib/terraform-vantage-agents/slurm-jwt /etc/systemd/system/vantage-slurm-jwks-refresh.timer /etc/systemd/system/vantage-slurm-jwks-refresh.service; do
      if [ -e "$f" ]; then echo "  $f is still there"; fail=1; else echo "  $f is gone"; fi
    done
    leftovers=$(find /etc/slurm -maxdepth 1 \( -name '.vantage-agents*' -o -name 'vantage-jwks.json' \) -print)
    if [ -n "$leftovers" ]; then echo "  the module left $leftovers"; fail=1; else echo "  no notes or merged key file left in /etc/slurm"; fi
    for unit in slurmctld slurmdbd slurmrestd; do
      systemctl is-active --quiet "$unit" || { echo "  $unit is not running"; fail=1; }
    done
    [ $fail -eq 0 ] || { echo "FAIL" >&2; exit 1; }
    echo "PASS"
    ;;
  *)
    sed -n '2,13p' "$0" >&2
    exit 2
    ;;
esac
