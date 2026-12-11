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

step "job log pipeline: relay records sent to the node's socket reach Loki, one tenant per user"
# Slurm puts the job's user in every record (from its credential); the last
# job has none, as a record from a misconfigured node might.
on "$node" 'sudo python3 -I -' <<'PY'
import json, socket, time
now = time.time_ns()
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
for job, user, at in ((4242, "alice", 3000), (4343, "bob", 2000), (4444, None, 1000)):
    base = {"cluster": "proof", "node": socket.gethostname(), "job_id": job, "sluid": f"sPROOF{job}"}
    if user:
        base["user_name"] = user
    recs = [
        {"v": 1, "type": "job_start", "time": now - at - 200, "slurm": {**base, "restart_count": 0, "partition": "debug", "account": "proof"}},
        {"v": 1, "type": "log", "time": now - at - 100, "slurm": {**base, "step_id": "batch", "task_id_global": 0, "task_id_local": 0}, "stream": "stdout", "body": f"proof line from job {job}"},
        {"v": 1, "type": "job_end", "time": now - at, "slurm": {**base, "restart_count": 0, "partition": "debug", "account": "proof"}},
    ]
    for r in recs:
        s.sendto(json.dumps(r).encode(), "/run/vantage-relay-io/relay-io.sock")
PY
# loki TENANTS [QUERY]: what Loki holds for those tenants, read on the monitoring machine.
loki() {
  local q=${2:-'{service_name="slurm-jobs"}'}
  on "$mon" "curl -fsS -G -H 'X-Scope-OrgID: $1' http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode query@- --data-urlencode start=\$(( \$(date +%s) - 900 ))000000000" <<<"$q"
}
found=""
for _ in $(seq 1 20); do
  found=$(loki 'slurm-alice|slurm-bob|slurm-_unattributed' || true)
  for j in 4242 4343 4444; do grep -q "proof line from job $j" <<<"$found" || continue 2; done
  grep -q 'job_end' <<<"$found" && break
  sleep 3
done
for j in 4242 4343 4444; do grep -q "proof line from job $j" <<<"$found" || fail "job $j's line is not in Loki"; done
grep -q '"slurm_user":"alice"' <<<"$found" || fail "the lines have no slurm_user"
found=$(loki slurm-alice)
grep -q 'proof line from job 4242' <<<"$found" || fail "alice's tenant does not hold her job"
grep -q 'job_end' <<<"$found" || fail "alice's tenant does not hold her job's events"
grep -q 'job 4343\|job 4444' <<<"$found" && fail "alice's tenant holds another user's job"
grep -q 'proof line from job 4444' <<<"$(loki slurm-_unattributed)" || fail "the job without a user is not in slurm-_unattributed"
# The user is a stream label; the partition and account, which Slurm names
# on job events only, are on the job's output lines too.
found=$(loki slurm-alice '{service_name="slurm-jobs", slurm_component="job", slurm_user="alice"} | slurm_partition="debug" | slurm_account="proof"')
grep -q 'proof line from job 4242' <<<"$found" || fail "alice's output line has no slurm_user label, or no partition and account"
on "$mon" 'sudo ls /var/lib/vantage-log-tenants' | LC_ALL=C sort | tr '\n' ' ' | grep -qx 'slurm-_unattributed slurm-alice slurm-bob ' || fail "the tenant list is not slurm-alice, slurm-bob and slurm-_unattributed"
on "$mon" 'sudo grep -rqv "^[A-Za-z0-9_.-]*$" /var/lib/vantage-log-tenants' && fail "the tenant list holds more than the names"
echo "in Loki, each user's in their own tenant, with its metadata"

step "the receiver refuses a push without the password"
code=$(on "$mon" "curl -s -o /dev/null -w '%{http_code}' -XPOST -d '{}' http://\$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p'):9880/")
[ "$code" = 401 ] || fail "an unauthenticated push got HTTP $code"
on "$mon" 'curl -fs -o /dev/null --max-time 3 http://127.0.0.1:3100/ready' || fail "Loki does not answer on the loopback"
if on "$node" "curl -s -o /dev/null --max-time 3 http://$mon:3100/ready"; then fail "Loki answers from another machine"; fi

step "Grafana: dashboards and data sources, Loki through the gate"
on "$mon" 'sudo bash -s' <<'CHECK'
set -euo pipefail
addr=$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
cfg=$(mktemp); printf 'user = "admin:%s"\n' "$(cat /var/lib/terraform-vantage-agents/monitoring/grafana-admin-password)" >"$cfg"
g() { curl -fsS -K "$cfg" "$@"; }
curl -s -o /dev/null -w '%{http_code}\n' -u admin:admin "http://$addr:3000/api/user" | grep -qx 401 || { echo "admin/admin still works"; exit 1; }
g "http://$addr:3000/api/search?folderUIDs=vantage-administrator" | python3 -c 'import json,sys; t=[d["title"] for d in json.load(sys.stdin)]; print(len(t), "dashboards"); assert len(t) >= 8, t'
for ds in prometheus influxdb loki; do
  g "http://$addr:3000/api/datasources/uid/$ds/health" | grep -q '"status":"OK"' || { echo "$ds data source is not healthy"; exit 1; }
done
g "http://$addr:3000/api/datasources/uid/loki" | grep -q '"url":"http://127.0.0.1:3101"' || { echo "Loki is not read through the gate"; exit 1; }
# Without the team sync there is no owner team: the job logs board goes where
# vdeployer files a cluster with no owner, and nothing sits at the root.
g "http://$addr:3000/api/dashboards/uid/slurm-proof-job-logs" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["meta"]["folderUid"] == "vantage-administrator", d["meta"]; assert d["dashboard"]["title"] == "proof - Job Logs", d["dashboard"]["title"]; assert not d["dashboard"].get("links"), d["dashboard"]["links"]' \
  || { echo "the job logs dashboard is not in the Administrator folder"; exit 1; }
g "http://$addr:3000/api/search?type=dash-db&limit=5000" | python3 -c 'import json,sys; root=[d["uid"] for d in json.load(sys.stdin) if not d.get("folderUid")]; assert not root, root' \
  || { echo "a dashboard sits at the root (General)"; exit 1; }
code=$(curl -s -o /dev/null -w '%{http_code}' -K "$cfg" "http://$addr:3000/api/orgs/name/Slurm%20job%20logs")
[ "$code" = 404 ] || { echo "a Slurm job logs organization exists (HTTP $code)"; exit 1; }
rm -f "$cfg"
echo "Grafana as expected"
CHECK

step "the gate: only a Grafana-signed user reads, and only Loki's read API"
on "$mon" 'bash -s' <<'CHECK'
set -euo pipefail
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
gate=http://127.0.0.1:3101
[ "$(code "$gate/loki/api/v1/labels")" = 403 ] || { echo "a read without a token passed"; exit 1; }
forged='eyJhbGciOiJFUzI1NiIsImtpZCI6ImlkLWZvcmdlZCJ9.eyJyb2xlIjoiQWRtaW4ifQ.AAAA'
[ "$(code -H "X-Grafana-Id: $forged" "$gate/loki/api/v1/labels")" = 403 ] || { echo "a forged token passed"; exit 1; }
[ "$(code -H 'X-Scope-OrgID: alice' "$gate/loki/api/v1/labels")" = 403 ] || { echo "a tenant header alone passed"; exit 1; }
[ "$(code -XPOST -H 'Content-Type: application/json' -d '{"streams":[]}' "$gate/loki/api/v1/push")" = 403 ] || { echo "a push passed"; exit 1; }
[ "$(code "$gate/loki/api/v1/tail?query=%7Bx%3D%22y%22%7D")" = 403 ] || { echo "a tail passed"; exit 1; }
echo "refused: no token, a forged one, a bare tenant header, push, tail"
CHECK

step "Grafana sign-in with a Vantage token: one organization, each user their own job logs"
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
print(token("alice", ["grafana:read"]))
print(token("bob", ["grafana:write"]))
print(token("proof-nobody", []))
PY
)
[ "${#tokens[@]}" = 4 ] || fail "could not make the test tokens"
orgs_of() { on "$node" "curl -fsS -H 'X-JWT-Assertion: $1' http://$mon:3000/api/user/orgs" | python3 -c 'import json, sys; print(",".join(sorted(o["name"] + ":" + o["role"] for o in json.load(sys.stdin))))'; }
got=$(orgs_of "${tokens[0]}") || fail "the admin could not sign in"
[ "$got" = "Main Org.:Admin" ] || fail "the admin's organizations: $got"
got=$(orgs_of "${tokens[1]}") || fail "alice could not sign in"
[ "$got" = "Main Org.:Viewer" ] || fail "alice's organizations: $got"
got=$(orgs_of "${tokens[2]}") || fail "bob could not sign in"
[ "$got" = "Main Org.:Editor" ] || fail "bob's organizations: $got"
code=$(on "$node" "curl -s -o /dev/null -w '%{http_code}' -H 'X-JWT-Assertion: ${tokens[3]}' http://$mon:3000/api/user/orgs")
[ "$code" = 401 ] || [ "$code" = 403 ] || fail "a token without a Grafana role got HTTP $code"
# jobs_of TOKEN: the jobs whose lines the user reads through Grafana's Loki data source.
jobs_of() {
  on "$node" "curl -fsS -XPOST -H 'X-JWT-Assertion: $1' -H 'Content-Type: application/json' http://$mon:3000/api/ds/query -d @-" <<'Q' | python3 -c '
import json, re, sys
found = set()
def walk(v):
    if isinstance(v, str):
        found.update(re.findall(r"proof line from job (\d+)", v))
    elif isinstance(v, list):
        for x in v: walk(x)
    elif isinstance(v, dict):
        for x in v.values(): walk(x)
walk(json.load(sys.stdin))
print(" ".join(sorted(found)))'
{"from": "now-1h", "to": "now", "queries": [{"refId": "A", "datasource": {"type": "loki", "uid": "loki"}, "expr": "{service_name=\"slurm-jobs\"}", "queryType": "range", "maxLines": 1000}]}
Q
}
got=$(jobs_of "${tokens[0]}") || fail "the admin could not query job logs"
[ "$got" = "4242 4343 4444" ] || fail "the admin reads jobs: $got"
got=$(jobs_of "${tokens[1]}") || fail "alice could not query job logs"
[ "$got" = "4242" ] || fail "alice reads jobs: $got"
got=$(jobs_of "${tokens[2]}") || fail "bob could not query job logs"
[ "$got" = "4343" ] || fail "bob reads jobs: $got"
# res TOKEN PATH: a Loki data source resource call through Grafana, as a dashboard variable makes it.
res() {
  if [ -n "${3:-}" ]; then
    on "$node" "curl -fsS -G -H 'X-JWT-Assertion: $1' http://$mon:3000/api/datasources/uid/loki/resources/$2 --data-urlencode query@-" <<<"$3"
  else
    on "$node" "curl -fsS -H 'X-JWT-Assertion: $1' http://$mon:3000/api/datasources/uid/loki/resources/$2"
  fi
}
values() { python3 -c 'import json, sys; d = json.load(sys.stdin); v = d.get("data", d.get("values")) or []; print(" ".join(sorted(str(x) for x in v)))'; }
got=$(res "${tokens[0]}" label/slurm_user/values | values) || fail "the admin could not list users"
[ "$got" = "_unattributed alice bob" ] || fail "the admin's user list: $got"
got=$(res "${tokens[1]}" label/slurm_user/values | values) || fail "alice could not list users"
[ "$got" = "alice" ] || fail "alice's user list: $got"
got=$(res "${tokens[0]}" detected_field/slurm_job_id/values '{service_name="slurm-jobs"}' | values) || fail "the admin could not list job ids"
[ "$got" = "4242 4343 4444" ] || fail "the admin's job id list: $got"
got=$(res "${tokens[1]}" detected_field/slurm_job_id/values '{service_name="slurm-jobs"}' | values) || fail "alice could not list job ids"
[ "$got" = "4242" ] || fail "alice's job id list: $got"
got=$(res "${tokens[1]}" detected_field/slurm_partition/values '{service_name="slurm-jobs", slurm_component="job"}' | values) || fail "alice could not list partitions"
[ "$got" = "debug" ] || fail "alice's partition list from output lines: $got"
echo "one organization; the admin reads every job, alice and bob only their own, no role refused; the dashboard lists come through the gate"

step "the team sync on a real Grafana: vdeployer's folders, and the job panel the console embeds"
"$here/prove_grafana_layout.sh" "$user" "$node" "$mon" "$port" "$key" "${tokens[0]}" "${tokens[1]}" || fail "the team sync's layout"

step "an earlier release's job logs organization goes on the next apply"
on "$mon" 'sudo bash -s' <<'OLD'
set -euo pipefail
addr=$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
cfg=$(mktemp); printf 'user = "admin:%s"\n' "$(cat /var/lib/terraform-vantage-agents/monitoring/grafana-admin-password)" >"$cfg"
curl -fsS -o /dev/null -K "$cfg" -XPOST -H 'Content-Type: application/json' -d '{"name":"Slurm job logs"}' "http://$addr:3000/api/orgs"
rm -f "$cfg"
install -m 0640 -o root -g grafana /dev/null /etc/grafana/vantage-agents-orgs.env
OLD

step "turn job logs off: the Slurm settings apply, the collectors go"
# An older version provisioned the job logs board into General from a provider
# and directory of its own. Plant that, as an upgrade would find it: the apply
# drops the provider and directory, and Grafana the board.
on "$mon" 'sudo bash -s' <<'PLANT' || fail "could not plant the old job logs board"
set -euo pipefail
install -d -m 0755 -o root -g grafana /var/lib/vantage-agents-job-logs-dashboard
printf '%s\n' '{"uid": "vantage-slurm-job-logs", "title": "Slurm job logs", "panels": [], "schemaVersion": 39}' >/var/lib/vantage-agents-job-logs-dashboard/slurm_job_logs.json
cat >/etc/grafana/provisioning/dashboards/old-job-logs.yaml <<'YAML'
apiVersion: 1
providers:
  - {name: vantage-job-logs, type: file, folder: "", disableDeletion: false, allowUiUpdates: false, options: {path: /var/lib/vantage-agents-job-logs-dashboard}}
YAML
systemctl restart grafana-server.service
addr=$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
cfg=$(mktemp); printf 'user = "admin:%s"\n' "$(cat /var/lib/terraform-vantage-agents/monitoring/grafana-admin-password)" >"$cfg"
for _ in $(seq 60); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' -K "$cfg" "http://$addr:3000/api/dashboards/uid/vantage-slurm-job-logs")" = 200 ] && break
  sleep 2
done
[ "$(curl -s -o /dev/null -w '%{http_code}' -K "$cfg" "http://$addr:3000/api/dashboards/uid/vantage-slurm-job-logs")" = 200 ]
# The new version's provider file has no such provider; this one stands in for the old file.
rm -f /etc/grafana/provisioning/dashboards/old-job-logs.yaml "$cfg"
PLANT
TF_VAR_collect_job_logs=false tf apply -auto-approve -input=false -no-color >"$here/observability/apply2.log" 2>&1 \
  || { tail -40 "$here/observability/apply2.log"; fail "the apply without job logs failed"; }
on "$node" 'test ! -e /etc/systemd/system/vantage-relay-io.service && test ! -e /run/vantage-relay-io' || fail "the collector is still there"
on "$node" 'grep -q "^MetricsType=metrics/openmetrics" /etc/slurm/slurm.conf && grep -q "^AcctGatherProfileType=acct_gather_profile/influxdb" /etc/slurm/slurm.conf && sudo grep -q "^ProfileInfluxDBHost=" /etc/slurm/acct_gather.conf' \
  || fail "the Slurm settings are not in place"
on "$node" "! grep -q RelayIO /etc/slurm/slurm.conf" || fail "relay settings left in slurm.conf"
on "$mon" '! systemctl is-active -q vantage-loki-gate.service loki.service vantage-log-receiver.service' || fail "the gate, Loki or the receiver still runs"
on "$mon" 'test ! -e /etc/grafana/vantage-agents-orgs.env' || fail "the old organization mapping is still there"
on "$mon" 'sudo bash -s' <<'CHECK' || fail "Grafana still has job logs"
set -euo pipefail
addr=$(ip -o route get 1.1.1.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
cfg=$(mktemp); printf 'user = "admin:%s"\n' "$(cat /var/lib/terraform-vantage-agents/monitoring/grafana-admin-password)" >"$cfg"
c() { curl -s -o /dev/null -w '%{http_code}' -K "$cfg" "$@"; }
[ "$(c "http://$addr:3000/api/datasources/uid/loki")" = 404 ] || { echo "the Loki data source is still there"; exit 1; }
[ "$(c "http://$addr:3000/api/dashboards/uid/slurm-proof-job-logs")" = 404 ] || { echo "the job logs dashboard is still there"; exit 1; }
[ ! -e /var/lib/vantage-agents-job-logs-dashboard ] || { echo "the old job logs dashboard directory is still there"; exit 1; }
[ "$(c "http://$addr:3000/api/dashboards/uid/vantage-slurm-job-logs")" = 404 ] || { echo "the old General job logs dashboard is still there"; exit 1; }
[ "$(c "http://$addr:3000/api/orgs/name/Slurm%20job%20logs")" = 404 ] || { echo "the old job logs organization is still there"; exit 1; }
rm -f "$cfg"
CHECK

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
