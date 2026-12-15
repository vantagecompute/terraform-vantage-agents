#!/bin/bash
# vref-agent: a timer-driven pass, installed by its own systemd-setup. It reads
# slurmrestd the way slurm-accounts-reconciler does: with tokens it signs
# itself, using its own copy of the Slurm token signing key.
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

preflight
get_token

remember_origin vref-agent vref-agent.timer vref-agent.path vref-agent.service
keep_image_settings vref-agent "$VREF_DIR/env" "$VREF_KEY_COPY"
fetch_binary vref-agent "$VREF_AGENT_VERSION" vref_agent_version

# Before anything of vref-agent's changes (the reconciler, installed before it,
# is not this check's to protect), and whether or not the binary is being
# replaced: a rerun with an unchanged pin keeps the installed build, and if that
# build cannot sign its own Slurm tokens, switching its settings to the key file
# and removing the token it reads would stop it reporting jobs while the apply
# reports success. The verified download is the build in question either way.
help=$("$STAGED" --help 2>&1 || true)
case $help in
  *VREF_AGENT_SLURM_TOKEN_KEY_FILE*) ;;
  *) die "the vref-agent build $VREF_AGENT_VERSION that the artifact CDN served does not read VREF_AGENT_SLURM_TOKEN_KEY_FILE, so it cannot sign its own Slurm tokens and this module no longer mints one for it. vref-agent was left as it was: its settings, token and token timer are untouched. Set vref_agent_version to a release that does, or set install_vref_agent to false." ;;
esac

if [ "$NEEDS_INSTALL" = 1 ]; then
  # The vref-agent build the CDN served up to 0.1.3 is the older cloud-side
  # agent and has no systemd-setup. Say so, instead of failing obscurely.
  help=$("$STAGED" systemd-setup --help 2>&1 || true)
  case $help in
    *systemd-setup*) ;;
    *) die "the vref-agent build $VREF_AGENT_VERSION that the artifact CDN served has no systemd-setup command, so it cannot be installed as a service. It is the older cloud-side agent. Set vref_agent_version to a release that includes the on-cluster agent, or set install_vref_agent to false." ;;
  esac
  say "installing vref-agent"
  "$STAGED" systemd-setup --slurm-user "$SLURM_USER"
fi
record_lock vref-agent "$VREF_AGENT_VERSION" "$SHA"

# vref-agent gets its own copy of the Slurm token signing key, after
# systemd-setup, which creates the vref-agent group and its directory.
install_file "$JWT_KEY_FILE" "$VREF_KEY_COPY" 0640 root vref-agent
install_key_sync
install_file "$HERE/vref-agent.env" "$VREF_DIR/env" 0600 root root

# Earlier releases of this module minted a Slurm token for a vrefagent user on
# a timer. The agent signs its own now, so remove the timer, its units, the
# script and the last token from a node one of them installed. The vrefagent
# user is left alone: it may hold an accounting association the site gave it.
if [ -e /etc/systemd/system/vref-agent-slurm-token.timer ]; then
  systemctl disable --now vref-agent-slurm-token.timer || true
fi
rm -f /etc/systemd/system/vref-agent-slurm-token.timer \
  /etc/systemd/system/vref-agent-slurm-token.service \
  /usr/local/sbin/vref-agent-slurm-token \
  "$VREF_DIR/slurm.token"

systemctl daemon-reload
systemctl enable --now vref-agent.timer vref-agent.path
say "vref-agent is installed"
