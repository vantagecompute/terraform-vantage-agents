# ---- How to reach the node ---------------------------------------------------

variable "host" {
  description = "IP address or DNS name of the node that already runs Slurm."
  type        = string

  validation {
    condition     = length(var.host) > 0
    error_message = "host must not be empty."
  }
}

variable "ssh_user" {
  description = "SSH user on the node. It must be root or have passwordless sudo."
  type        = string

  validation {
    condition     = length(var.ssh_user) > 0
    error_message = "ssh_user must not be empty."
  }
}

variable "ssh_private_key" {
  description = "Contents of the SSH private key, for example file(\"~/.ssh/id_ed25519\"). It is the key itself, not a path."
  type        = string
  sensitive   = true
}

variable "ssh_port" {
  description = "SSH port of the node."
  type        = number
  default     = 22
}

# ---- Who the cluster is ------------------------------------------------------

variable "client_id" {
  description = "The cluster's Keycloak client ID, which is the cluster ID."
  type        = string

  validation {
    condition     = length(var.client_id) > 0 && !can(regex("[\\r\\n]", var.client_id))
    error_message = "client_id must be set and must not contain a line break."
  }
}

variable "client_secret" {
  description = "The cluster's Keycloak client secret."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.client_secret) > 0 && !can(regex("[\\r\\n]", var.client_secret))
    error_message = "client_secret must be set and must not contain a line break."
  }
}

variable "oidc_base_url" {
  description = "Keycloak base URL without /realms/vantage, for example https://auth.vantagecompute.ai."
  type        = string

  validation {
    condition     = can(regex("^https?://", var.oidc_base_url))
    error_message = "oidc_base_url must start with http:// or https://."
  }
}

variable "api_base_url" {
  description = "Base URL of the Vantage API the presence agent reports to, for example https://apis.vantagecompute.ai."
  type        = string

  validation {
    condition     = can(regex("^https?://", var.api_base_url))
    error_message = "api_base_url must start with http:// or https://."
  }
}

# ---- slurm-accounts-reconciler -----------------------------------------------

variable "ldap_url" {
  description = "LDAP URL of your Vantage organization."
  type        = string

  validation {
    condition     = length(var.ldap_url) > 0 && !can(regex("[\\r\\n]", var.ldap_url))
    error_message = "ldap_url must be set and must not contain a line break."
  }
}

variable "ldap_organization_id" {
  description = "Your Vantage organization ID."
  type        = string

  validation {
    condition     = length(var.ldap_organization_id) > 0 && !can(regex("[\\r\\n]", var.ldap_organization_id))
    error_message = "ldap_organization_id must be set and must not contain a line break."
  }
}

variable "ldap_bind_password" {
  description = "The LDAP bind password."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.ldap_bind_password) > 0 && !can(regex("[\\r\\n]", var.ldap_bind_password))
    error_message = "ldap_bind_password must be set and must not contain a line break."
  }
}

# ---- vref-agent --------------------------------------------------------------

variable "install_vref_agent" {
  description = "Install vref-agent. Turn it off until a vref-agent release with an on-cluster systemd-setup is published."
  type        = bool
  default     = true
}

variable "vref_api_url" {
  description = "Base URL of vref-api. Required when install_vref_agent is true."
  type        = string
  default     = ""

  validation {
    condition     = var.vref_api_url == "" || can(regex("^https?://", var.vref_api_url))
    error_message = "vref_api_url must start with http:// or https://."
  }
}

variable "vref_container_engine" {
  description = "pyxis or apptainer. Leave empty when the cluster runs neither."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "pyxis", "apptainer"], var.vref_container_engine)
    error_message = "vref_container_engine must be empty, pyxis or apptainer."
  }
}

# ---- Presence agent ----------------------------------------------------------

variable "install_presence_agent" {
  description = "Install cluster-presence-agent, which makes the cluster show as Connected in Vantage."
  type        = bool
  default     = true
}

# ---- Tunnel: vantage-auth-proxy and vantage-tunnel-client ---------------------

variable "install_tunnel" {
  description = "Install vantage-auth-proxy and vantage-tunnel-client, which make slurmrestd (and any proxy_endpoints) reachable from Vantage. Off by default: a node can get them from the separate terraform-vantage-tunnel module instead, and the two must not both manage one node."
  type        = bool
  default     = false
}

variable "vantage_url" {
  description = "The Vantage web app URL of your environment, for example https://app.vantagecompute.ai. The tunnel client derives its endpoints from it, and the auth proxy its public URL. Required when install_tunnel is true."
  type        = string
  default     = ""

  validation {
    condition     = var.vantage_url == "" || can(regex("^(https?://)?[A-Za-z0-9.-]+(:[0-9]+)?/?$", var.vantage_url))
    error_message = "vantage_url must be a bare URL such as https://app.vantagecompute.ai, with no path."
  }
}

variable "cluster_name" {
  description = "The short cluster name the auth proxy serves Slurm under (/slurm-api/<cluster_name>/). Empty derives it from client_id the way the Juju charm does: the client ID without its trailing organization ID."
  type        = string
  default     = ""

  validation {
    condition     = var.cluster_name == "" || can(regex("^[A-Za-z0-9._-]+$", var.cluster_name))
    error_message = "cluster_name may hold letters, digits, dot, underscore and hyphen only."
  }
}

variable "tunnel_client_version" {
  description = "vantage-tunnel-client version, or null to follow release_track. Pin it in production."
  type        = string
  default     = null
}

variable "auth_proxy_version" {
  description = "vantage-auth-proxy version, or null to follow release_track. The module needs 0.1.9 or newer. Pin it in production."
  type        = string
  default     = null
}

variable "tunnel_transport" {
  description = "Transport of the tunnel client: auto, quic or yamux. Empty leaves the client's own default (auto)."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "auto", "quic", "yamux"], var.tunnel_transport)
    error_message = "tunnel_transport must be empty, auto, quic or yamux."
  }
}

variable "proxy_endpoints" {
  description = <<-EOT
    Extra services the auth proxy serves next to slurmrestd, keyed by name, for
    example Grafana:
      grafana = {
        prefix = "/grafana", target = "http://10.0.0.7:3000",
        token_header = "X-JWT-Assertion", omit_cluster = true,
        browser_session = true, application = true, login_param = "auth_token"
      }
    A service is served at https://<client_id>.clusters.<env><prefix>/<cluster_name>/,
    or at <prefix>/ with omit_cluster.
  EOT
  type = map(object({
    prefix          = string
    target          = string
    token_header    = optional(string, "")
    omit_cluster    = optional(bool, false)
    browser_session = optional(bool, false)
    application     = optional(bool, false)
    login_param     = optional(string, "")
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for name, ep in var.proxy_endpoints :
      can(regex("^[A-Za-z0-9._-]+$", name)) && name != "slurmrestd"
    ])
    error_message = "proxy_endpoints keys must be names of letters, digits, dot, underscore and hyphen, and not slurmrestd, which the module serves itself."
  }

  validation {
    condition = alltrue([
      for ep in values(var.proxy_endpoints) :
      can(regex("^(/[A-Za-z0-9._~-]+)+$", ep.prefix)) && !can(regex("(^|/)[.]{1,2}(/|$)", ep.prefix))
    ])
    error_message = "Every proxy_endpoints prefix must be an absolute path such as /grafana, with no trailing slash and no . or .. segment."
  }

  validation {
    condition = alltrue(flatten([
      for a, ea in var.proxy_endpoints : [
        for b, eb in merge(var.proxy_endpoints, { slurmrestd = { prefix = "/slurm-api" } }) :
        a == b || !(ea.prefix == eb.prefix || startswith(ea.prefix, "${eb.prefix}/") || startswith(eb.prefix, "${ea.prefix}/"))
      ]
    ]))
    error_message = "proxy_endpoints prefixes must not be equal to, or nested in, each other or /slurm-api: the auth proxy refuses to start with overlapping routes."
  }

  validation {
    condition = alltrue([
      for ep in values(var.proxy_endpoints) :
      can(regex("^(https?://)?[^/[:space:]\"]+/?$", ep.target))
    ])
    error_message = "Every proxy_endpoints target must be host:port or an http(s) URL with no path (the auth proxy refuses a target with a path), and no spaces or quotes."
  }

  validation {
    condition = alltrue([
      for ep in values(var.proxy_endpoints) :
      ep.login_param == "" || (ep.browser_session && can(regex("^[A-Za-z0-9_.-]+$", ep.login_param)) && lower(ep.login_param) != "vjwt")
    ])
    error_message = "A proxy_endpoints login_param needs browser_session = true, may hold letters, digits, dot, underscore and hyphen only, and must not be vjwt."
  }

  validation {
    condition = alltrue([
      for ep in values(var.proxy_endpoints) :
      can(regex("^[A-Za-z0-9-]*$", ep.token_header)) && lower(ep.token_header) != "authorization" && !startswith(lower(ep.token_header), "x-slurm-")
    ])
    error_message = "A proxy_endpoints token_header must be an HTTP header name, and not Authorization or an X-Slurm- header, which the auth proxy refuses."
  }

  validation {
    condition = alltrue([
      for ep in values(var.proxy_endpoints) :
      ep.prefix != "/vdeployer" && !startswith(ep.prefix, "/vdeployer/") && !(ep.omit_cluster && ep.prefix == "/healthz")
    ])
    error_message = "A proxy_endpoints prefix must not be /vdeployer, under /vdeployer/, or /healthz with omit_cluster: the auth proxy serves those routes itself."
  }
}

# ---- SSSD --------------------------------------------------------------------

variable "install_sssd" {
  description = "Install and configure SSSD against your organization's Vantage LDAP directory (ldap_url, ldap_organization_id, ldap_bind_password), as the vantage-sssd Juju charm does: NSS and PAM user resolution, home directories created at first login, and SSH keys from LDAP. Off by default: the Vantage image already has SSSD."
  type        = bool
  default     = false
}

# ---- Slurm's trust in Vantage tokens ----------------------------------------------

variable "configure_slurm_jwt" {
  description = "Make slurmctld and slurmdbd accept Vantage user tokens, so requests through the tunnel reach Slurm: put the realm's keys (<oidc_base_url>/realms/vantage/protocol/openid-connect/certs) next to their configuration, add jwks= and userclaimfield=preferred_username to AuthAltParameters (and auth/jwt to AuthAltTypes), restart them, and refresh the keys hourly. Without it, or the same done another way (the Vantage image, or the vantage-slurmctld charm's vantage-oidc relation), Slurm answers them with HTTP 511. Destroy takes it back."
  type        = bool
  default     = false
}

variable "slurm_jwt_hosts" {
  description = "With configure_slurm_jwt: the machines that run slurmctld or slurmdbd (backup controllers too), reached with the same ssh_user, ssh_port and ssh_private_key as host. Empty means host itself. Each machine's daemons are found by their systemd units, and their configuration through SLURM_CONF."
  type        = list(string)
  default     = []

  validation {
    condition     = length(distinct(var.slurm_jwt_hosts)) == length(var.slurm_jwt_hosts) && alltrue([for h in var.slurm_jwt_hosts : trimspace(h) != ""])
    error_message = "slurm_jwt_hosts must not repeat a machine or hold an empty name."
  }
}

# ---- Removal -----------------------------------------------------------------

variable "uninstall_on_destroy" {
  description = "When a component is destroyed (terraform destroy, or its install_* turned off), remove what the module installed for it and put back what it changed. Set it to false, and apply, to have destroy leave the node as it is."
  type        = bool
  default     = true
}

# ---- Where things come from --------------------------------------------------

variable "artifacts_url" {
  description = "Where the binaries are downloaded from."
  type        = string
  default     = "https://vantage-artifacts.vantagecompute.ai"
}

variable "release_track" {
  description = "The release line, MAJOR.MINOR, each binary follows: the newest release on it, so a 0.2 release never reaches a node on 0.1. A version variable below overrides it for one binary."
  type        = string
  default     = "0.1"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.release_track))
    error_message = "release_track must be a release line, MAJOR.MINOR, such as 0.1."
  }
}

variable "reconciler_version" {
  description = "slurm-accounts-reconciler version, or null to follow release_track. The track can move under you, and Terraform will not notice, so pin it in production."
  type        = string
  default     = null
}

variable "vref_agent_version" {
  description = "vref-agent version, or null to follow release_track. Pin it in production."
  type        = string
  default     = null
}

variable "presence_agent_version" {
  description = "cluster-presence-agent version, or null to follow release_track. Pin it in production."
  type        = string
  default     = null
}

variable "slurmrestd_url" {
  description = "The cluster's slurmrestd. With vref-agent installed it must be https, or http on this node's loopback address: vref-agent signs a token for slurm_user on every call and refuses to send it in the clear to another host."
  type        = string
  nullable    = false
  default     = "http://127.0.0.1:6820"

  validation {
    condition     = can(regex("^https?://[^/[:space:]]+", var.slurmrestd_url))
    error_message = "slurmrestd_url must start with http:// or https://."
  }
}

variable "slurmrestd_tls_ca_file" {
  description = "Path on the node of a PEM bundle to verify an https slurmrestd with, on top of the system roots. For a slurmrestd whose certificate chains to the cluster's own authority. Empty when slurmrestd_url is http or its certificate is publicly trusted."
  type        = string
  nullable    = false
  default     = ""

  validation {
    condition     = var.slurmrestd_tls_ca_file == "" || can(regex("^/[^[:space:]\"]+$", var.slurmrestd_tls_ca_file))
    error_message = "slurmrestd_tls_ca_file must be an absolute path with no white space or double quote."
  }
}

variable "slurm_user" {
  description = "The user slurmctld runs as. The reconciler and vref-agent sign their Slurm tokens for it. Not root: both agents refuse it."
  type        = string
  default     = "slurm"

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]*$", var.slurm_user)) && var.slurm_user != "root"
    error_message = "slurm_user must be a user name other than root: the agents sign their Slurm tokens for it and refuse root."
  }
}
