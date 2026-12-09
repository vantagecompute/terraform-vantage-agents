# Installs the Vantage agents on a node that already runs Slurm, over SSH:
# slurm-accounts-reconciler, vref-agent and cluster-presence-agent, and
# optionally the tunnel (vantage-auth-proxy and vantage-tunnel-client) and SSSD.
#
# Each component is one terraform_data resource that uploads a private staging
# directory (settings, templates and an install script) and runs the script as
# root. The script is idempotent. A resource runs again only when its inputs
# change (a version, a setting, or the module's own scripts), so a second apply
# changes nothing.
#
# Each component also has an uninstall resource, which does nothing until it is
# destroyed (terraform destroy, or the component's install_* turned off) and
# then runs scripts/uninstall.sh for it. It is a resource of its own so that
# replacing an install resource, on an upgrade or a -replace, never uninstalls.

locals {
  oidc_issuer  = "${trim(var.oidc_base_url, "/")}/realms/vantage"
  api_base_url = trim(var.api_base_url, "/")

  # Fixed by the Vantage image and the binaries, not part of the interface.
  arch                = "linux-amd64"
  token_path          = "/protocol/openid-connect/token"
  lock_file           = "/etc/vantage/artifacts.lock"
  staging_dir         = "/var/cache/vantage-agents"
  state_dir           = "/var/lib/terraform-vantage-agents"
  jwt_key_file        = "/etc/slurm/jwt_hs256.key"
  reconciler_dir      = "/etc/vantage/slurm-accounts-reconciler"
  reconciler_key_copy = "/etc/vantage/slurm-accounts-reconciler/jwt_hs256.key"
  reconciler_helper   = "/opt/vantage/bin/slurm-accounts-reconciler-identity"
  vref_dir            = "/etc/vantage/vref-agent"
  vref_key_copy       = "/etc/vantage/vref-agent/jwt_hs256.key"

  # A CA bundle verifies nothing over http, and vref-agent refuses the pairing,
  # so it is only passed on for an https slurmrestd.
  slurmrestd_is_https    = startswith(var.slurmrestd_url, "https://")
  slurmrestd_tls_ca_file = local.slurmrestd_is_https ? var.slurmrestd_tls_ca_file : ""
  # Where vref-agent may send a token it signed: over TLS, or to this node.
  slurmrestd_is_loopback = can(regex("^http://(localhost|127\\.[0-9]+\\.[0-9]+\\.[0-9]+|\\[::1\\])(:[0-9]+)?(/.*)?$", var.slurmrestd_url))

  # The realm's public keys, which Slurm checks Vantage user tokens with.
  jwks_url = "${local.oidc_issuer}/protocol/openid-connect/certs"
  # The machines whose slurmctld and slurmdbd the module configures, by a key
  # known at plan time: "primary" for host itself (which may come from another
  # resource, and may change without an uninstall on the old address), else
  # each name in slurm_jwt_hosts.
  slurm_jwt_hosts = !var.configure_slurm_jwt ? {} : length(var.slurm_jwt_hosts) > 0 ? { for h in var.slurm_jwt_hosts : h => h } : { primary = var.host }

  presence_dir      = "/etc/vantage/cluster-presence-agent"
  presence_interval = 60
  ldap_base_dn      = "dc=vantagecompute,dc=ai"
  # One install or uninstall at a time on the node: Terraform may run an
  # uninstall (a component turned off) next to an install, and both rewrite
  # shared files such as /etc/vantage/artifacts.lock.
  run_as_root = "if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash %s; else sudo -n flock /run/terraform-vantage-agents.lock bash %s; fi"

  # ---- Tunnel ----------------------------------------------------------------
  # The same values the vantage-cluster-tunnel charm and v8x write.
  vantage_url = trimsuffix(can(regex("^https?://", var.vantage_url)) ? var.vantage_url : "https://${var.vantage_url}", "/")
  # app.dev.vantagecompute.ai -> dev.vantagecompute.ai
  vantage_env = replace(lower(try(regex("^https?://([^/:]+)", local.vantage_url)[0], "")), "/^(app|apis|api)[.]/", "")
  # The client ID is <cluster name>-<organization ID>.
  cluster_name = var.cluster_name != "" ? var.cluster_name : try(
    regex("^(.+)-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$", var.client_id)[0],
    split("-", var.client_id)[0],
  )
  auth_proxy_dir    = "/etc/vantage/vantage-auth-proxy"
  tunnel_client_dir = "/etc/vantage/vantage-tunnel-client"
  # The auth proxy listens on loopback only, never on 6820, so the tunnel
  # reaches slurmrestd through the proxy alone.
  proxy_listen_port = 8888
  # Upstreams of the auth proxy: slurmrestd first, then the extra endpoints in
  # name order. A target without a scheme is plain http.
  proxy_upstreams = concat(
    [{
      name            = "slurmrestd"
      prefix          = "/slurm-api"
      target          = trimsuffix(var.slurmrestd_url, "/")
      cafile          = local.slurmrestd_tls_ca_file
      pq              = local.slurmrestd_tls_ca_file != ""
      token_header    = ""
      omit_cluster    = false
      browser_session = false
      application     = false
      login_param     = ""
    }],
    [for name in sort(keys(var.proxy_endpoints)) : {
      name            = name
      prefix          = var.proxy_endpoints[name].prefix
      target          = trimsuffix(can(regex("^https?://", var.proxy_endpoints[name].target)) ? var.proxy_endpoints[name].target : "http://${var.proxy_endpoints[name].target}", "/")
      cafile          = ""
      pq              = false
      token_header    = var.proxy_endpoints[name].token_header
      omit_cluster    = var.proxy_endpoints[name].omit_cluster
      browser_session = var.proxy_endpoints[name].browser_session
      application     = var.proxy_endpoints[name].application
      login_param     = var.proxy_endpoints[name].login_param
    }],
  )

  # ---- SSSD --------------------------------------------------------------------
  sssd_domain        = "vantagecompute.ai"
  sssd_search_base   = "ou=${var.ldap_organization_id},ou=organizations,${local.ldap_base_dn}"
  sssd_bind_dn       = "cn=sssd-binder,ou=ServiceAccounts,${local.sssd_search_base}"
  sssd_access_filter = "vantageClusterAccess=cn=${var.client_id},ou=Clusters,${local.sssd_search_base}"

  # Values for the systemd env files sit inside double quotes, so a backslash
  # and a double quote must be escaped.
  env = {
    for name, value in {
      client_id            = var.client_id
      client_secret        = var.client_secret
      ldap_url             = var.ldap_url
      ldap_organization_id = var.ldap_organization_id
      ldap_bind_password   = var.ldap_bind_password
      vantage_url          = local.vantage_url
      cluster_name         = local.cluster_name
    } : name => replace(replace(value, "\\", "\\\\"), "\"", "\\\"")
  }

  # Settings for the install scripts, quoted for the shell. A component gets
  # the shared settings plus its own, so changing one component's version does
  # not rerun the others.
  shell_settings = {
    for group, settings in {
      common = {
        CLIENT_ID     = var.client_id
        CLIENT_SECRET = var.client_secret
        OIDC_ISSUER   = local.oidc_issuer
        TOKEN_PATH    = local.token_path
        ARTIFACTS_URL = var.artifacts_url
        ARCH          = local.arch
        LOCK_FILE     = local.lock_file
        STAGING_DIR   = local.staging_dir
        STATE_DIR     = local.state_dir
        SLURM_USER    = var.slurm_user
        JWT_KEY_FILE  = local.jwt_key_file
        # Both, for every component: the key sync unit keeps each copy that
        # exists in step with Slurm's key, whichever component installed it.
        RECONCILER_KEY_COPY = local.reconciler_key_copy
        VREF_KEY_COPY       = local.vref_key_copy
      }
      reconciler = {
        RECONCILER_VERSION         = coalesce(var.reconciler_version, var.release_track)
        RECONCILER_DIR             = local.reconciler_dir
        RECONCILER_IDENTITY_HELPER = local.reconciler_helper
      }
      vref = {
        VREF_AGENT_VERSION = coalesce(var.vref_agent_version, var.release_track)
        VREF_DIR           = local.vref_dir
      }
      presence = {
        PRESENCE_AGENT_VERSION = coalesce(var.presence_agent_version, var.release_track)
        PRESENCE_DIR           = local.presence_dir
      }
      tunnel = {
        TUNNEL_CLIENT_VERSION = coalesce(var.tunnel_client_version, var.release_track)
        AUTH_PROXY_VERSION    = coalesce(var.auth_proxy_version, var.release_track)
        AUTH_PROXY_DIR        = local.auth_proxy_dir
        TUNNEL_CLIENT_DIR     = local.tunnel_client_dir
        AUTH_PROXY_CA_FILE    = local.slurmrestd_tls_ca_file
      }
      sssd = {
        SSSD_DOMAIN = local.sssd_domain
      }
      # Not merged with common: the Slurm machines need no credentials.
      slurm_jwt = {
        STATE_DIR = local.state_dir
        JWKS_URL  = local.jwks_url
      }
    } : group => { for name, value in settings : name => "'${replace(value, "'", "'\\''")}'" }
  }

  install_env = merge(
    {
      for component in ["reconciler", "vref", "presence", "tunnel", "sssd"] : component => templatefile(
        "${path.module}/templates/install.env.tftpl",
        { settings = merge(local.shell_settings.common, local.shell_settings[component]) }
      )
    },
    { slurm_jwt = templatefile("${path.module}/templates/install.env.tftpl", { settings = local.shell_settings.slurm_jwt }) },
  )

  reconciler_env = templatefile("${path.module}/templates/slurm-accounts-reconciler.env.tftpl", {
    ldap_url             = local.env.ldap_url
    ldap_organization_id = local.env.ldap_organization_id
    ldap_bind_password   = local.env.ldap_bind_password
    client_id            = local.env.client_id
    ldap_base_dn         = local.ldap_base_dn
    slurmrestd_url       = var.slurmrestd_url
    slurm_user           = var.slurm_user
    key_file             = local.reconciler_key_copy
    tls_ca_file          = local.slurmrestd_tls_ca_file
  })

  vref_env = templatefile("${path.module}/templates/vref-agent.env.tftpl", {
    vref_api_url     = var.vref_api_url
    oidc_issuer      = local.oidc_issuer
    client_id        = local.env.client_id
    client_secret    = local.env.client_secret
    slurmrestd_url   = var.slurmrestd_url
    key_file         = local.vref_key_copy
    slurm_user       = var.slurm_user
    tls_ca_file      = local.slurmrestd_tls_ca_file
    container_engine = var.vref_container_engine
  })

  presence_env = templatefile("${path.module}/templates/cluster-presence-agent.env.tftpl", {
    oidc_domain      = trimprefix(trimprefix(local.oidc_issuer, "https://"), "http://")
    client_id        = local.env.client_id
    client_secret    = local.env.client_secret
    use_https        = startswith(var.oidc_base_url, "http://") ? "false" : "true"
    api_base_url     = local.api_base_url
    interval_seconds = local.presence_interval
  })

  auth_proxy_env = templatefile("${path.module}/templates/vantage-auth-proxy.env.tftpl", {
    cluster_name   = local.env.cluster_name
    issuer         = local.oidc_issuer
    audience       = local.env.client_id
    listen         = "127.0.0.1:${local.proxy_listen_port}"
    public_url     = "https://${var.client_id}.clusters.${local.vantage_env}"
    session_secret = sha256("vantage-auth-proxy session:${var.client_secret}")
  })

  tunnel_client_env = templatefile("${path.module}/templates/vantage-tunnel-client.env.tftpl", {
    client_id     = local.env.client_id
    client_secret = local.env.client_secret
    vantage_url   = local.env.vantage_url
    forward_port  = local.proxy_listen_port
    transport     = var.tunnel_transport
  })

  proxy_yaml = templatefile("${path.module}/templates/proxy.yaml.tftpl", {
    upstreams = local.proxy_upstreams
  })

  sssd_conf = templatefile("${path.module}/templates/sssd.conf.tftpl", {
    domain        = local.sssd_domain
    ldap_uri      = var.ldap_url
    search_base   = local.sssd_search_base
    bind_dn       = local.sssd_bind_dn
    bind_password = var.ldap_bind_password
    access_filter = local.sssd_access_filter
  })

  # One private staging directory per component on the node.
  stage = {
    reconciler = "/tmp/vantage-agents-reconciler"
    vref       = "/tmp/vantage-agents-vref-agent"
    presence   = "/tmp/vantage-agents-presence-agent"
    tunnel     = "/tmp/vantage-agents-tunnel"
    sssd       = "/tmp/vantage-agents-sssd"
    slurm_jwt  = "/tmp/vantage-agents-slurm-jwt"
  }

  # What an uninstall resource keeps in its state: how to reach the node, and
  # whether to uninstall at all. Destroy-time provisioners can read nothing
  # else, and they read these values as of the last apply.
  connection = {
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
  }
}

# ---- Install -----------------------------------------------------------------

resource "terraform_data" "reconciler" {
  depends_on = [terraform_data.uninstall_reconciler]

  triggers_replace = [sha256(join("\n", [
    local.install_env.reconciler,
    local.reconciler_env,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/reconciler.sh"),
  ]))]

  connection {
    type        = "ssh"
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.reconciler}", "mkdir -m 0700 ${local.stage.reconciler}"]
  }
  provisioner "file" {
    content     = local.install_env.reconciler
    destination = "${local.stage.reconciler}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.reconciler}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/reconciler.sh"
    destination = "${local.stage.reconciler}/reconciler.sh"
  }
  provisioner "file" {
    content     = local.reconciler_env
    destination = "${local.stage.reconciler}/slurm-accounts-reconciler.env"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.reconciler}/reconciler.sh", "${local.stage.reconciler}/reconciler.sh")]
  }
}

resource "terraform_data" "vref_agent" {
  count      = var.install_vref_agent ? 1 : 0
  depends_on = [terraform_data.reconciler, terraform_data.uninstall_vref_agent]

  triggers_replace = [sha256(join("\n", [
    local.install_env.vref,
    local.vref_env,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/vref_agent.sh"),
  ]))]

  lifecycle {
    precondition {
      condition     = var.vref_api_url != ""
      error_message = "vref_api_url is required when install_vref_agent is true."
    }
    # vref-agent refuses both at start, on every timer tick, after an apply that
    # succeeded. Fail the plan instead.
    precondition {
      condition     = local.slurmrestd_is_https || local.slurmrestd_is_loopback
      error_message = "With vref-agent installed, slurmrestd_url must be https, or http on this node's loopback address (localhost, 127.0.0.1, [::1]): vref-agent signs a token for slurm_user on every call and refuses to send it in the clear to another host. Set slurmrestd_tls_ca_file for a private authority, or install_vref_agent = false."
    }
    precondition {
      condition     = var.slurmrestd_tls_ca_file == "" || local.slurmrestd_is_https
      error_message = "slurmrestd_tls_ca_file is set, but slurmrestd_url is plain http, where no certificate is checked. Use an https URL, or leave the CA file empty."
    }
  }

  connection {
    type        = "ssh"
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.vref}", "mkdir -m 0700 ${local.stage.vref}"]
  }
  provisioner "file" {
    content     = local.install_env.vref
    destination = "${local.stage.vref}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.vref}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/vref_agent.sh"
    destination = "${local.stage.vref}/vref_agent.sh"
  }
  provisioner "file" {
    content     = local.vref_env
    destination = "${local.stage.vref}/vref-agent.env"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.vref}/vref_agent.sh", "${local.stage.vref}/vref_agent.sh")]
  }
}

resource "terraform_data" "sssd" {
  count      = var.install_sssd ? 1 : 0
  depends_on = [terraform_data.reconciler, terraform_data.vref_agent, terraform_data.uninstall_sssd]

  triggers_replace = [sha256(join("\n", [
    local.install_env.sssd,
    local.sssd_conf,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/sssd.sh"),
  ]))]

  connection {
    type        = "ssh"
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.sssd}", "mkdir -m 0700 ${local.stage.sssd}"]
  }
  provisioner "file" {
    content     = local.install_env.sssd
    destination = "${local.stage.sssd}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.sssd}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/sssd.sh"
    destination = "${local.stage.sssd}/sssd.sh"
  }
  provisioner "file" {
    content     = local.sssd_conf
    destination = "${local.stage.sssd}/sssd.conf"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.sssd}/sssd.sh", "${local.stage.sssd}/sssd.sh")]
  }
}

resource "terraform_data" "tunnel" {
  count      = var.install_tunnel ? 1 : 0
  depends_on = [terraform_data.reconciler, terraform_data.vref_agent, terraform_data.sssd, terraform_data.uninstall_tunnel]

  triggers_replace = [sha256(join("\n", [
    local.install_env.tunnel,
    local.auth_proxy_env,
    local.tunnel_client_env,
    local.proxy_yaml,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/tunnel.sh"),
  ]))]

  lifecycle {
    precondition {
      condition     = var.vantage_url != ""
      error_message = "vantage_url is required when install_tunnel is true, for example https://app.vantagecompute.ai."
    }
    precondition {
      condition     = local.vantage_env != ""
      error_message = "vantage_url has no host name the module can derive the cluster's public URL from."
    }
    precondition {
      condition     = local.cluster_name != ""
      error_message = "cluster_name could not be derived from client_id. Set cluster_name."
    }
    # The auth proxy refuses to start on an upstream target with a path.
    precondition {
      condition     = can(regex("^https?://[^/[:space:]\"]+/?$", var.slurmrestd_url))
      error_message = "With install_tunnel, slurmrestd_url must be scheme://host:port with no path, such as http://127.0.0.1:6820: the auth proxy refuses an upstream target with a path."
    }
  }

  connection {
    type        = "ssh"
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.tunnel}", "mkdir -m 0700 ${local.stage.tunnel}"]
  }
  provisioner "file" {
    content     = local.install_env.tunnel
    destination = "${local.stage.tunnel}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.tunnel}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/tunnel.sh"
    destination = "${local.stage.tunnel}/tunnel.sh"
  }
  provisioner "file" {
    content     = local.auth_proxy_env
    destination = "${local.stage.tunnel}/vantage-auth-proxy.env"
  }
  provisioner "file" {
    content     = local.tunnel_client_env
    destination = "${local.stage.tunnel}/vantage-tunnel-client.env"
  }
  provisioner "file" {
    content     = local.proxy_yaml
    destination = "${local.stage.tunnel}/proxy.yaml"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.tunnel}/tunnel.sh", "${local.stage.tunnel}/tunnel.sh")]
  }
}

# Last, so Vantage shows the cluster as Connected only once everything else is
# installed.
resource "terraform_data" "presence_agent" {
  count = var.install_presence_agent ? 1 : 0
  # Last, Slurm's trust in Vantage tokens included: Connected in Vantage means
  # the cluster answers.
  depends_on = [terraform_data.reconciler, terraform_data.vref_agent, terraform_data.sssd, terraform_data.tunnel, terraform_data.slurm_jwt, terraform_data.uninstall_presence_agent]

  triggers_replace = [sha256(join("\n", [
    local.install_env.presence,
    local.presence_env,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/presence_agent.sh"),
  ]))]

  connection {
    type        = "ssh"
    host        = var.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.presence}", "mkdir -m 0700 ${local.stage.presence}"]
  }
  provisioner "file" {
    content     = local.install_env.presence
    destination = "${local.stage.presence}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.presence}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/presence_agent.sh"
    destination = "${local.stage.presence}/presence_agent.sh"
  }
  provisioner "file" {
    content     = local.presence_env
    destination = "${local.stage.presence}/cluster-presence-agent.env"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.presence}/presence_agent.sh", "${local.stage.presence}/presence_agent.sh")]
  }
}

# Slurm's trust in Vantage tokens, on each machine that runs slurmctld or
# slurmdbd. Independent of the agents: it may be other machines.
resource "terraform_data" "slurm_jwt" {
  for_each   = local.slurm_jwt_hosts
  depends_on = [terraform_data.uninstall_slurm_jwt]

  triggers_replace = [sha256(join("\n", [
    each.value,
    local.install_env.slurm_jwt,
    file("${path.module}/scripts/lib.sh"),
    file("${path.module}/scripts/slurm_jwt.sh"),
    file("${path.module}/scripts/slurm_jwt.py"),
  ]))]

  connection {
    type        = "ssh"
    host        = each.value
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf ${local.stage.slurm_jwt}", "mkdir -m 0700 ${local.stage.slurm_jwt}"]
  }
  provisioner "file" {
    content     = local.install_env.slurm_jwt
    destination = "${local.stage.slurm_jwt}/install.env"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/lib.sh"
    destination = "${local.stage.slurm_jwt}/lib.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/slurm_jwt.sh"
    destination = "${local.stage.slurm_jwt}/slurm_jwt.sh"
  }
  provisioner "file" {
    source      = "${path.module}/scripts/slurm_jwt.py"
    destination = "${local.stage.slurm_jwt}/slurm_jwt.py"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "${local.stage.slurm_jwt}/slurm_jwt.sh", "${local.stage.slurm_jwt}/slurm_jwt.sh")]
  }
}

# ---- Uninstall ---------------------------------------------------------------
#
# Created before, and destroyed after, the install resource they belong to.
# Their dependencies run the other way round from the installs, so a destroy
# uninstalls the presence agent first (the cluster shows as disconnected before
# anything else goes) and the shared pieces last. Each one only has destroy-time
# provisioners, which may refer to nothing but self: the connection and the
# uninstall_on_destroy switch are kept in input for that.

resource "terraform_data" "uninstall_shared" {
  input = {
    component  = "shared"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_reconciler" {
  depends_on = [terraform_data.uninstall_shared]

  input = {
    component  = "reconciler"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_vref_agent" {
  count      = var.install_vref_agent ? 1 : 0
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_reconciler]

  input = {
    component  = "vref"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_sssd" {
  count      = var.install_sssd ? 1 : 0
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_reconciler, terraform_data.uninstall_vref_agent]

  input = {
    component  = "sssd"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_tunnel" {
  count      = var.install_tunnel ? 1 : 0
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_reconciler, terraform_data.uninstall_vref_agent, terraform_data.uninstall_sssd]

  input = {
    component  = "tunnel"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_presence_agent" {
  count      = var.install_presence_agent ? 1 : 0
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_reconciler, terraform_data.uninstall_vref_agent, terraform_data.uninstall_sssd, terraform_data.uninstall_tunnel, terraform_data.uninstall_slurm_jwt]

  input = {
    component  = "presence"
    enabled    = var.uninstall_on_destroy
    connection = local.connection
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_slurm_jwt" {
  for_each = local.slurm_jwt_hosts
  # Destroyed before the shared pieces, like every other component.
  depends_on = [terraform_data.uninstall_shared]

  input = {
    component  = "slurm-jwt"
    enabled    = var.uninstall_on_destroy
    connection = merge(local.connection, { host = each.value })
  }

  connection {
    type        = "ssh"
    host        = self.input.connection.host
    port        = self.input.connection.port
    user        = self.input.connection.user
    private_key = self.input.connection.private_key
    agent       = false
  }

  provisioner "remote-exec" {
    when   = destroy
    inline = ["rm -rf /tmp/vantage-agents-uninstall-${self.input.component}", "mkdir -m 0700 /tmp/vantage-agents-uninstall-${self.input.component}"]
  }
  provisioner "file" {
    when        = destroy
    source      = "${path.module}/scripts/uninstall.sh"
    destination = "/tmp/vantage-agents-uninstall-${self.input.component}/uninstall.sh"
  }
  provisioner "remote-exec" {
    when   = destroy
    inline = ["d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}
