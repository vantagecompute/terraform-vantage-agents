#!/bin/bash
# The cluster pieces on two throwaway Ubuntu 26.04 VMs, end to end. Run from
# the repository root:
#   tests/prove_observability.sh <user> <node> <monitor> <port> <private-key-file>
# The node becomes a Slurm machine (tests/prepare_slurm.sh: Ubuntu's Slurm,
# which has no relay_io); the monitor is a bare VM. Both are changed for good
# until the final destroy, which must leave them as they were.
set -euo pipefail
user=$1 node=$2 mon=$3 port=$4 key=$5
here=$(cd "$(dirname "$0")" && pwd)
ssh_opts=(-p "$port" -i "$key" -o StrictHostKeyChecking=accept-new -o BatchMode=yes)
# shellcheck disable=SC2029 # the commands are meant for the remote shell
on() { local h=$1; shift; ssh "${ssh_opts[@]}" "$user@$h" "$@"; }
step() { printf '\n== %s\n' "$*"; }
fail() { echo "FAILED: $*" >&2; exit 1; }
tf() {
  (cd "$here/observability" && TF_VAR_node=$node TF_VAR_monitor=$mon TF_VAR_ssh_port=$port TF_VAR_ssh_user=$user \
    TF_VAR_ssh_private_key="$(cat "$key")" terraform "$@")
}
# What a machine looks like, for the comparison after destroy.
snapshot() {
  on "$1" 'sudo bash -s' <<'SNAP'
dpkg-query -W -f='${Package} ${Status}\n' | awk '$4 == "installed" {print $1}' | sort | sha256sum | cut -c1-16
cut -d: -f1 /etc/passwd | sort | tr '\n' ' '; echo
sha256sum /etc/fstab /etc/exports 2>/dev/null | cut -c1-16
ls /etc/systemd/system | sort | sha256sum | cut -c1-16
ls /etc/ssh/sshd_config.d /etc/apt/sources.list.d 2>/dev/null | tr '\n' ' '; echo
for f in /etc/slurm/slurm.conf /etc/slurm/slurm.conf.site /etc/slurm/acct_gather.conf; do [ -e "$f" ] && sha256sum "$f" | cut -c1-16; done
findmnt -n -o TARGET,FSTYPE /home /vref-work 2>/dev/null || true
ls -d /opt/* /var/lib/terraform-vantage-agents 2>/dev/null | tr '\n' ' '; echo
SNAP
}

# Ubuntu's daily upgrade must not change a machine between the snapshot and
# the comparison (a VM restored from a snapshot runs its missed upgrade at
# once, a new kernel included). The timers are stopped for the run only, which
# changes no file the comparison reads, and an upgrade already running ends
# first: it holds the apt lock the module needs too.
hold_upgrades() {
  # shellcheck disable=SC2016 # expanded on the machine, not here
  on "$1" 'sudo systemctl stop apt-daily.timer apt-daily-upgrade.timer
for i in $(seq 1 180); do
  systemctl is-active -q apt-daily.service apt-daily-upgrade.service || exit 0
  sleep 5
done
echo "an unattended upgrade still runs after 15 minutes" >&2; exit 1'
}
release_upgrades() { on "$1" 'sudo systemctl start apt-daily.timer apt-daily-upgrade.timer' || true; }
step "hold Ubuntu's daily upgrades for the run"
hold_upgrades "$node" || fail "the node's unattended upgrade did not finish"
hold_upgrades "$mon" || fail "the monitoring machine's unattended upgrade did not finish"
trap 'release_upgrades "$node"; release_upgrades "$mon"' EXIT

step "prepare the Slurm machine"
scp -P "$port" -i "$key" -o StrictHostKeyChecking=accept-new "$here/stub_cdn.py" "$here/prepare_slurm.sh" "$user@$node:"
on "$node" "sudo bash prepare_slurm.sh $node" >/dev/null
# Grafana reads the realm keys from the stub on the node, over https.
on "$node" 'cat /var/lib/stub-cdn/tls.crt' | on "$mon" 'sudo tee /usr/local/share/ca-certificates/stub-cdn.crt >/dev/null && sudo update-ca-certificates >/dev/null'
before_node=$(snapshot "$node")
before_mon=$(snapshot "$mon")

step "apply with job logs: the Slurm settings must refuse a Slurm without relay_io"
tf init -input=false >/dev/null
if tf apply -auto-approve -input=false -no-color >"$here/observability/apply1.log" 2>&1; then
  fail "the apply took collect_job_logs on a Slurm without relay_io"
fi
grep -q 'collect_job_logs needs Slurm 26.11 or newer' "$here/observability/apply1.log" \
  || { tail -40 "$here/observability/apply1.log"; fail "the apply failed for another reason"; }
[ "$(grep -c 'Error:' "$here/observability/apply1.log")" = 1 ] || { grep -A8 'Error:' "$here/observability/apply1.log"; fail "more than the expected error"; }
echo "refused, as it should be"

step "SSH still logs in to the node with /home over NFS"
on "$node" 'findmnt -n -o FSTYPE /home | grep -qx nfs4 && test -r /etc/ssh/authorized_keys/'"$user" || fail "/home is not NFS, or the key was not moved"
on "$node" "stat -c '%a' /vref-work/proof-f007be17-2786-4577-aa91-c3836447feea" | grep -qx 1777 || fail "the cluster's vref directory is not 1777"
on "$node" 'touch /vref-work/proof-f007be17-2786-4577-aa91-c3836447feea/x && rm /vref-work/proof-f007be17-2786-4577-aa91-c3836447feea/x'

step "job log pipeline: relay records sent to the node's socket reach Loki"
on "$node" 'sudo python3 -I -' <<'PY'
import json, socket, time
now = time.time_ns()
base = {"cluster": "proof", "node": socket.gethostname(), "job_id": 4242, "sluid": "sPROOF"}
recs = [
    {"v": 1, "type": "job_start", "time": now - 2000, "slurm": {**base, "restart_count": 0, "partition": "debug", "account": "proof"}},
    {"v": 1, "type": "log", "time": now - 1000, "slurm": {**base, "user_name": "alice", "step_id": "batch", "task_id_global": 0, "task_id_local": 0}, "stream": "stdout", "body": "proof line from job 4242"},
    {"v": 1, "type": "job_end", "time": now, "slurm": {**base, "restart_count": 0, "partition": "debug", "account": "proof"}},
]
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
for r in recs:
    s.sendto(json.dumps(r).encode(), "/run/vantage-relay-io/relay-io.sock")
PY
found=""
for _ in $(seq 1 20); do
  found=$(on "$mon" "curl -fsS -G http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={service_name=\"slurm-jobs\"} | slurm_job_id=\"4242\"' --data-urlencode start=\$(( \$(date +%s) - 900 ))000000000" || true)
  grep -q 'proof line from job 4242' <<<"$found" && grep -q 'job_end' <<<"$found" && break
  sleep 3
done
grep -q 'proof line from job 4242' <<<"$found" || fail "the job's line is not in Loki"
grep -q '"slurm_user":"alice"' <<<"$found" || fail "the line has no slurm_user"
echo "in Loki, with its metadata"

step "the receiver refuses a push without the password"
code=$(on "$mon" "curl -s -o /dev/null -w '%{http_code}' -XPOST -d '{}' http://\$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p'):9880/")
[ "$code" = 401 ] || fail "an unauthenticated push got HTTP $code"
on "$mon" 'curl -fs -o /dev/null --max-time 3 http://127.0.0.1:3100/ready' || fail "Loki does not answer on the loopback"
if on "$node" "curl -s -o /dev/null --max-time 3 http://$mon:3100/ready"; then fail "Loki answers from another machine"; fi

step "Grafana: dashboards, data sources, the job logs organization"
on "$mon" 'sudo bash -s' <<'CHECK'
set -euo pipefail
addr=$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
cfg=$(mktemp); printf 'user = "admin:%s"\n' "$(cat /var/lib/terraform-vantage-agents/monitoring/grafana-admin-password)" >"$cfg"
g() { curl -fsS -K "$cfg" "$@"; }
curl -s -o /dev/null -w '%{http_code}\n' -u admin:admin "http://$addr:3000/api/user" | grep -qx 401 || { echo "admin/admin still works"; exit 1; }
g "http://$addr:3000/api/search?folderUIDs=vantage-administrator" | python3 -c 'import json,sys; t=[d["title"] for d in json.load(sys.stdin)]; print(len(t), "dashboards"); assert len(t) >= 8, t'
for ds in prometheus influxdb; do
  g "http://$addr:3000/api/datasources/uid/$ds/health" | grep -q '"status":"OK"' || { echo "$ds data source is not healthy"; exit 1; }
done
g "http://$addr:3000/api/datasources/uid/loki" -o /dev/null -w '%{http_code}\n' 2>/dev/null | grep -qx 200 && { echo "Loki is in the main organization"; exit 1; } || true
org=$(g "http://$addr:3000/api/orgs/name/Slurm%20job%20logs" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
g -H "X-Grafana-Org-Id: $org" "http://$addr:3000/api/datasources/uid/loki/health" | grep -q '"status":"OK"' || { echo "Loki is not healthy in the logs organization"; exit 1; }
g -H "X-Grafana-Org-Id: $org" "http://$addr:3000/api/dashboards/uid/vantage-slurm-job-logs" -o /dev/null
rm -f "$cfg"
echo "Grafana as expected"
CHECK

step "Grafana sign-in with a Vantage token: admins keep the logs organization"
# Realm keys on the stub, and tokens signed with them, as Keycloak would.
mapfile -t tokens < <(on "$node" "sudo python3 -I - https://$node:8443/realms/vantage proof-f007be17-2786-4577-aa91-c3836447feea" <<'PY'
import base64, json, os, subprocess, sys, time
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
key = "/var/lib/stub-cdn/proof-jwt.key"
if not os.path.exists(key):
    subprocess.run(["openssl", "genrsa", "-out", key, "2048"], check=True, capture_output=True)
mod = subprocess.run(["openssl", "rsa", "-in", key, "-noout", "-modulus"], check=True, capture_output=True, text=True).stdout
n = bytes.fromhex(mod.strip().split("=", 1)[1])
with open("/var/lib/stub-cdn/jwks.json", "w") as f:
    json.dump({"keys": [{"kty": "RSA", "kid": "proof", "use": "sig", "alg": "RS256", "n": b64(n), "e": "AQAB"}]}, f)
iss, aud = sys.argv[1], sys.argv[2]
def token(user, roles):
    now = int(time.time())
    head = b64(json.dumps({"alg": "RS256", "typ": "JWT", "kid": "proof"}).encode())
    # Grafana passes over a token without "sub"; Keycloak's always have one.
    body = b64(json.dumps({"sub": "sub-" + user, "iss": iss, "aud": aud, "iat": now, "exp": now + 3600, "preferred_username": user,
                           "email": user + "@example.test", "resource_access": {aud: {"application_roles": roles}}}).encode())
    sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key], input=f"{head}.{body}".encode(), check=True, capture_output=True).stdout
    return f"{head}.{body}.{b64(sig)}"
print(token("proof-admin", ["grafana:admin"]))
print(token("proof-viewer", ["grafana:read"]))
print(token("proof-nobody", []))
PY
)
[ "${#tokens[@]}" = 3 ] || fail "could not make the test tokens"
orgs_of() { on "$node" "curl -fsS -H 'X-JWT-Assertion: $1' http://$mon:3000/api/user/orgs" | python3 -c 'import json, sys; print(",".join(sorted(o["name"] + ":" + o["role"] for o in json.load(sys.stdin))))'; }
got=$(orgs_of "${tokens[0]}") || fail "the admin could not sign in"
[ "$got" = "Main Org.:Admin,Slurm job logs:Admin" ] || fail "the admin's organizations: $got"
# The timer adds admins too; a sign-in after it must not take them out again.
on "$mon" 'sudo systemctl start vantage-grafana-log-org.service'
got=$(orgs_of "${tokens[0]}") || fail "the admin could not sign in again"
[ "$got" = "Main Org.:Admin,Slurm job logs:Admin" ] || fail "the admin's organizations after the sync: $got"
got=$(orgs_of "${tokens[1]}") || fail "the viewer could not sign in"
[ "$got" = "Main Org.:Viewer" ] || fail "the viewer's organizations: $got"
code=$(on "$node" "curl -s -o /dev/null -w '%{http_code}' -H 'X-JWT-Assertion: ${tokens[2]}' http://$mon:3000/api/user/orgs")
[ "$code" = 401 ] || [ "$code" = 403 ] || fail "a token without a Grafana role got HTTP $code"
echo "admin in both organizations, viewer in the main one, no role refused"

step "turn job logs off: the Slurm settings apply, the collectors go"
TF_VAR_collect_job_logs=false tf apply -auto-approve -input=false -no-color >"$here/observability/apply2.log" 2>&1 \
  || { tail -40 "$here/observability/apply2.log"; fail "the apply without job logs failed"; }
on "$node" 'test ! -e /etc/systemd/system/vantage-relay-io.service && test ! -e /run/vantage-relay-io' || fail "the collector is still there"
on "$node" 'grep -q "^MetricsType=metrics/openmetrics" /etc/slurm/slurm.conf && grep -q "^AcctGatherProfileType=acct_gather_profile/influxdb" /etc/slurm/slurm.conf && sudo grep -q "^ProfileInfluxDBHost=" /etc/slurm/acct_gather.conf' \
  || fail "the Slurm settings are not in place"
on "$node" "! grep -q RelayIO /etc/slurm/slurm.conf" || fail "relay settings left in slurm.conf"

step "Prometheus scrapes slurmctld and every exporter"
up=""
for _ in $(seq 1 30); do
  up=$(on "$mon" 'curl -fsS http://127.0.0.1:9090/api/v1/targets' | python3 -c '
import json, sys
t = json.load(sys.stdin)["data"]["activeTargets"]
print(" ".join(sorted(x["labels"]["job"] + "=" + x["health"] for x in t)))' || true)
  ok=1
  for j in slurm-jobs slurm-nodes node slurm-job slurm-alloc; do grep -q "$j=up" <<<"$up" || ok=0; done
  [ "$ok" = 1 ] && ! grep -q '=down\|=unknown' <<<"$up" && break
  sleep 5
done
echo "$up"
grep -q '=down\|=unknown' <<<"$up" && fail "a target is not up"
for j in slurm-jobs slurm-nodes node slurm-job slurm-alloc; do grep -q "$j=up" <<<"$up" || fail "no $j target"; done

step "a second plan changes nothing"
TF_VAR_collect_job_logs=false tf plan -detailed-exitcode -input=false -no-color >"$here/observability/plan.log" 2>&1 \
  || { grep -E '^  # |Plan:' "$here/observability/plan.log"; fail "the second plan is not empty"; }

step "destroy: both machines as they were"
TF_VAR_collect_job_logs=false tf destroy -auto-approve -input=false -no-color >"$here/observability/destroy.log" 2>&1 \
  || { tail -40 "$here/observability/destroy.log"; fail "destroy failed"; }
after_node=$(snapshot "$node")
after_mon=$(snapshot "$mon")
diff <(echo "$before_node") <(echo "$after_node") || fail "the node is not as it was"
diff <(echo "$before_mon") <(echo "$after_mon") || fail "the monitoring machine is not as it was"
echo
echo "PROVEN: observability, job logs, profiling and shared storage, and back"
