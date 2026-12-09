#!/bin/bash
# The tunnel: vantage-auth-proxy and vantage-tunnel-client, each installed by
# its own systemd-setup, configured as the vantage-cluster-tunnel Juju charm
# configures them. The tunnel client carries Vantage's traffic to the auth
# proxy on 127.0.0.1:8888, which checks each user's Vantage token and passes
# the request on to slurmrestd (and to any extra proxy_endpoints).
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

# The browser features (public URL, session cookie, omitcluster, and so on)
# that the settings below use came in this release.
AUTH_PROXY_MIN_VERSION=0.1.9
CA_WATCH=vantage-auth-proxy-slurm-ca

preflight_base
get_token

# Checked before anything on the node changes: a run that stops here leaves
# the running services as they were.
if [ -n "$AUTH_PROXY_CA_FILE" ] && [ ! -s "$AUTH_PROXY_CA_FILE" ]; then
  die "slurmrestd_tls_ca_file $AUTH_PROXY_CA_FILE is missing or empty on the node, so the auth proxy could not verify slurmrestd."
fi

# ---- vantage-auth-proxy --------------------------------------------------------

CHANGED=0
RESTART_MARKER="$STATE_DIR/vantage-auth-proxy.restart-pending"
remember_origin vantage-auth-proxy vantage-auth-proxy.service
keep_image_settings vantage-auth-proxy "$AUTH_PROXY_DIR/env" "$AUTH_PROXY_DIR/proxy.yaml" \
  /etc/systemd/system/vantage-auth-proxy.service.d/upstreams.conf
fetch_binary vantage-auth-proxy "$AUTH_PROXY_VERSION" auth_proxy_version

version=$("$STAGED" --version 2>/dev/null | grep -oE '[0-9]+[.][0-9]+[.][0-9]+' | head -n1 || true)
if [ -z "$version" ] || [ "$(printf '%s\n%s\n' "$AUTH_PROXY_MIN_VERSION" "$version" | sort -V | head -n1)" != "$AUTH_PROXY_MIN_VERSION" ]; then
  die "the vantage-auth-proxy build $AUTH_PROXY_VERSION that the artifact CDN served is ${version:-of unknown version}, and this module needs $AUTH_PROXY_MIN_VERSION or newer. Set auth_proxy_version to a newer release."
fi

if [ "$NEEDS_INSTALL" = 1 ]; then
  say "installing vantage-auth-proxy $version"
  "$STAGED" systemd-setup
  mark_changed
fi
record_lock vantage-auth-proxy "$AUTH_PROXY_VERSION" "$SHA"

# systemd-setup leaves the settings directory root-only. The proxy runs as its
# own user and reads proxy.yaml itself, so the directory must let its group in,
# or the proxy restarts in a loop on "permission denied". The env file stays
# root-only: systemd reads it before dropping privileges.
install -d -m 0750 -o root -g vantage-auth-proxy "$AUTH_PROXY_DIR"
install_file "$HERE/vantage-auth-proxy.env" "$AUTH_PROXY_DIR/env" 0600 root root
install_file "$HERE/proxy.yaml" "$AUTH_PROXY_DIR/proxy.yaml" 0640 root vantage-auth-proxy

# The upstreams come from proxy.yaml only, which the unit systemd-setup writes
# does not pass, so a drop-in adds it.
cat >"$HERE/upstreams.conf" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Service]
ExecStart=
ExecStart=/usr/bin/vantage-auth-proxy -f $AUTH_PROXY_DIR/proxy.yaml
UNIT
install_file "$HERE/upstreams.conf" /etc/systemd/system/vantage-auth-proxy.service.d/upstreams.conf 0644 root root

# An https slurmrestd is verified against its own authority. The proxy reads
# that bundle once, when it starts, so a path unit restarts it whenever the
# bundle changes, as the charm does on each update-status.
if [ -n "$AUTH_PROXY_CA_FILE" ]; then
  runuser -u vantage-auth-proxy -- test -r "$AUTH_PROXY_CA_FILE" \
    || die "slurmrestd_tls_ca_file $AUTH_PROXY_CA_FILE is not readable by the vantage-auth-proxy user."
  cat >"$HERE/ca-watch.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Restart vantage-auth-proxy after the slurmrestd CA bundle changes

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl try-restart vantage-auth-proxy.service
UNIT
  cat >"$HERE/ca-watch.path" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Watch the slurmrestd CA bundle for vantage-auth-proxy

[Path]
PathChanged=$AUTH_PROXY_CA_FILE
Unit=$CA_WATCH.service

[Install]
WantedBy=multi-user.target
UNIT
  install_file "$HERE/ca-watch.service" "/etc/systemd/system/$CA_WATCH.service" 0644 root root
  install_file "$HERE/ca-watch.path" "/etc/systemd/system/$CA_WATCH.path" 0644 root root
  systemctl daemon-reload
  systemctl enable --now "$CA_WATCH.path"
elif [ -e "/etc/systemd/system/$CA_WATCH.path" ]; then
  # slurmrestd moved to plain http: nothing to watch any more.
  systemctl disable --now "$CA_WATCH.path" || true
  rm -f "/etc/systemd/system/$CA_WATCH.path" "/etc/systemd/system/$CA_WATCH.service"
fi

disable_image_unit vantage-auth-proxy.path
systemctl daemon-reload
start_service vantage-auth-proxy.service
say "vantage-auth-proxy is installed"

# ---- vantage-tunnel-client -----------------------------------------------------

# shellcheck disable=SC2034 # read by lib.sh
CHANGED=0
# shellcheck disable=SC2034
RESTART_MARKER="$STATE_DIR/vantage-tunnel-client.restart-pending"
remember_origin vantage-tunnel-client vantage-tunnel-client.service
keep_image_settings vantage-tunnel-client "$TUNNEL_CLIENT_DIR/env"
fetch_binary vantage-tunnel-client "$TUNNEL_CLIENT_VERSION" tunnel_client_version
if [ "$NEEDS_INSTALL" = 1 ]; then
  say "installing vantage-tunnel-client"
  "$STAGED" systemd-setup
  mark_changed
fi
record_lock vantage-tunnel-client "$TUNNEL_CLIENT_VERSION" "$SHA"

install_file "$HERE/vantage-tunnel-client.env" "$TUNNEL_CLIENT_DIR/env" 0600 root root

disable_image_unit vantage-tunnel-client.path
systemctl daemon-reload
start_service vantage-tunnel-client.service
say "vantage-tunnel-client is installed"
