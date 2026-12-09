#!/bin/bash
# cluster-presence-agent: reports this cluster's presence to Vantage once a
# minute, which is what makes the cluster show as Connected. Installed by its
# own systemd-setup, as v8x does.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

preflight
get_token

remember_origin cluster-presence-agent cluster-presence-agent.timer cluster-presence-agent.service
keep_image_settings cluster-presence-agent "$PRESENCE_DIR/env"
fetch_binary cluster-presence-agent "$PRESENCE_AGENT_VERSION" presence_agent_version
if [ "$NEEDS_INSTALL" = 1 ]; then
  say "installing cluster-presence-agent"
  "$STAGED" systemd-setup
fi
record_lock cluster-presence-agent "$PRESENCE_AGENT_VERSION" "$SHA"

install_file "$HERE/cluster-presence-agent.env" "$PRESENCE_DIR/env" 0600 root root

systemctl daemon-reload
systemctl enable --now cluster-presence-agent.timer
say "cluster-presence-agent is installed"
