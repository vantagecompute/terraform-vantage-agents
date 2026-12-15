#!/bin/bash
# Check what the module left on the node for the tunnel. Test use only. Run as
# root on the VM, after the baseline apply:
#   ssh user@vm 'sudo bash -s' < tests/verify_tunnel.sh
set -uo pipefail
fail=0
check() { # check "description" command...
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; fail=1; fi
}
# shellcheck disable=SC2317,SC2329  # called through check()
mode_owner_group() { [ "$(stat -c '%a %U %G' "$1")" = "$2 $3 $4" ]; }

proxy=/etc/vantage/vantage-auth-proxy
client=/etc/vantage/vantage-tunnel-client

check "the proxy settings directory lets the proxy's group in" mode_owner_group "$proxy" 750 root vantage-auth-proxy
check "the proxy env is 0600 root" mode_owner_group "$proxy/env" 600 root root
check "proxy.yaml is readable by the proxy's group only" mode_owner_group "$proxy/proxy.yaml" 640 root vantage-auth-proxy
check "the proxy's service user can read proxy.yaml" runuser -u vantage-auth-proxy -- test -r "$proxy/proxy.yaml"
check "the tunnel client env is 0600 root" mode_owner_group "$client/env" 600 root root

# The test client ID is test-cluster-<organization ID>.
check "the proxy serves the cluster under its short name" grep -qxF 'VANTAGE_AUTHPROXY_CLUSTER="test-cluster"' "$proxy/env"
check "the proxy checks the token audience is the client ID" grep -qxF 'VANTAGE_AUTHPROXY_AUDIENCE="test-cluster-f007be17-2786-4577-aa91-c3836447feea"' "$proxy/env"
check "the proxy listens on loopback 8888 only" grep -qxF 'VANTAGE_AUTHPROXY_LISTEN="127.0.0.1:8888"' "$proxy/env"
check "the proxy knows its public URL" grep -qxF 'VANTAGE_AUTHPROXY_PUBLICURL="https://test-cluster-f007be17-2786-4577-aa91-c3836447feea.clusters.example.test"' "$proxy/env"
check "the proxy has a session secret" grep -qE '^VANTAGE_AUTHPROXY_SESSIONSECRET="[0-9a-f]{64}"$' "$proxy/env"
check "the tunnel client forwards to the proxy" grep -qxF 'PROXY_BIND_PORT="8888"' "$client/env"
check "the tunnel client knows the Vantage URL" grep -qxF 'TUNNEL_CLIENT_VANTAGE_URL="https://app.example.test"' "$client/env"
check "the tunnel client env escapes the secret" \
  grep -qxF 'OIDC_CLIENT_SECRET="a \"quoted\" \\ it'"'"'s secret"' "$client/env"

check "slurmrestd is the first upstream" bash -c "grep -A1 '^  upstreams:' $proxy/proxy.yaml | grep -qxF '    \"slurmrestd\":'"
check "slurmrestd is reached on loopback by default" grep -qxF '      target: "http://127.0.0.1:6820"' "$proxy/proxy.yaml"
check "grafana is an upstream" grep -qxF '    "grafana":' "$proxy/proxy.yaml"
check "grafana's target got a scheme" grep -qxF '      target: "http://127.0.0.1:3000"' "$proxy/proxy.yaml"
check "grafana is served without the cluster in its path" grep -qxF '      omitcluster: true' "$proxy/proxy.yaml"
check "grafana logs in with auth_token" grep -qxF '      loginparam: "auth_token"' "$proxy/proxy.yaml"
check "no CA is set for an http slurmrestd" bash -c "! grep -q cafile $proxy/proxy.yaml"

check "the proxy is started with proxy.yaml" grep -qxF "ExecStart=/usr/bin/vantage-auth-proxy -f $proxy/proxy.yaml" /etc/systemd/system/vantage-auth-proxy.service.d/upstreams.conf
for unit in vantage-auth-proxy.service vantage-tunnel-client.service; do
  check "$unit is enabled" systemctl is-enabled "$unit"
  check "$unit is running" systemctl is-active "$unit"
done
for name in vantage-auth-proxy vantage-tunnel-client; do
  check "$name follows the 0.1 track" grep -Eq "^$name 0[.]1 [0-9a-f]{64}\$" /etc/vantage/artifacts.lock
  check "the module noted it brought $name" grep -qx module "/var/lib/terraform-vantage-agents/$name.origin"
done

exit "$fail"
