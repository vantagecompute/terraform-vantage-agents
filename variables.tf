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

# ---- The cluster's other machines ---------------------------------------------------

variable "cluster_hosts" {
  description = <<-EOT
    The cluster's machines by role, reached with the same ssh_user, ssh_port and
    ssh_private_key as host. Give each machine by an address the others reach it
    at (Prometheus scrapes it, and the NFS server exports to it). host may be one
    of them. Used by install_sssd (every machine), install_observability,
    collect_job_logs, job_profiling and install_shared_storage:
      slurmctld = ["10.0.0.2"]            # controllers, backups too
      slurmdbd  = ["10.0.0.3"]
      slurmd    = ["10.0.0.10", "10.0.0.11"]
      login     = ["10.0.0.5"]            # login or sackd machines
      slurmrestd = ["10.0.0.6"]
  EOT
  type = object({
    slurmctld  = optional(list(string), [])
    slurmdbd   = optional(list(string), [])
    slurmd     = optional(list(string), [])
    login      = optional(list(string), [])
    slurmrestd = optional(list(string), [])
  })
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for h in concat(var.cluster_hosts.slurmctld, var.cluster_hosts.slurmdbd, var.cluster_hosts.slurmd, var.cluster_hosts.login, var.cluster_hosts.slurmrestd) :
      can(regex("^[A-Za-z0-9.:-]+$", h)) && h != "primary"
    ])
    error_message = "cluster_hosts must hold IP addresses or host names only."
  }
}

# ---- Observability: Prometheus, Grafana, exporters ----------------------------------

variable "install_observability" {
  description = "Set up a monitoring machine (monitoring_host) as the vantage-observability Juju charm does: Prometheus scraping slurmctld's own metrics, a node exporter on every machine, the per-job exporter on every slurmd and the allocation exporter on the first slurmctld; Grafana with the Slurm dashboards, signing users in with their Vantage token and served at /grafana through the tunnel (install_tunnel). Needs cluster_hosts.slurmctld. Sets MetricsType=metrics/openmetrics in slurm.conf when it is not set."
  type        = bool
  default     = false
}

variable "monitoring_host" {
  description = "The machine for Prometheus, Grafana, Loki and InfluxDB, reached like host. A machine of its own is best (2 cores, 4 GB, 40 GB disk for 15 days of metrics and 30 of logs). Required with install_observability."
  type        = string
  default     = ""
}

variable "metrics_retention_days" {
  description = "How long Prometheus keeps metrics."
  type        = number
  default     = 15
}

variable "scrape_interval" {
  description = "How often Prometheus scrapes, as a Prometheus duration."
  type        = string
  default     = "30s"
}

variable "metering" {
  description = "With install_observability: Prometheus sends the billed Slurm usage series to the Vantage metering (https://apis.<env>/metering/v1/write) as the cluster's client, which must hold metering:slurm-usage:upsert, as the charm does. Needs vantage_url."
  type        = bool
  default     = true
}

variable "grafana_teams_sync" {
  description = "With install_observability: mirror the cluster's Vantage teams into Grafana every minute (a team, its members and a folder per Vantage team, the Slurm dashboards under the owner team's slurm/<cluster>, as vdeployer lays them out), and keep the Administrator folder to admins, as the charm does. Needs vantage_url."
  type        = bool
  default     = true
}

variable "grafana_owner_team" {
  description = "The Vantage team whose Grafana folder holds the cluster's Slurm dashboards, under slurm/<cluster> (v8x passes --team). Empty: a team named after the client id, else the cluster's only team; with several teams the boards go in the Administrator folder."
  type        = string
  default     = ""
}

variable "grafana_version" {
  description = "The Grafana OSS version installed from apt.grafana.com."
  type        = string
  default     = "13.3.2"
}

# ---- Job logs and job profiling ---------------------------------------------------------

variable "collect_job_logs" {
  description = "With install_observability: collect every job's output with Slurm 26.11's relay (RelayIOPlugin=relay_io/uds_json, RelayIODefaultEnabled=yes), a collector on each slurmd machine, and Loki on the monitoring machine. In Grafana, the cluster's Cluster Logging and Job Logs boards sit with its other boards, in the owner team's folder (Administrator without one): the owner team's members read their own jobs' output there, Grafana admins every job's. Needs Slurm 26.11 or newer. While a job is relayed, Slurm writes its output files as root, so disk quotas and ulimit -f do not apply to them."
  type        = bool
  default     = false
}

variable "job_log_retention_days" {
  description = "How long Loki keeps job output."
  type        = number
  default     = 30
}

variable "job_profiling" {
  description = "With install_observability: per-task CPU, memory, disk and network series of every job, written by Slurm's acct_gather_profile/influxdb plugin to InfluxDB on the monitoring machine, shown by the Job Profiling dashboard, as the charm's influxdb relation does."
  type        = bool
  default     = false
}

variable "job_profiling_retention_days" {
  description = "How long InfluxDB keeps job profiles."
  type        = number
  default     = 7
}

# ---- Shared storage ----------------------------------------------------------------

variable "install_shared_storage" {
  description = <<-EOT
    Share /home and /vref-work over NFS, as the bundle's vantage-nfs-server units
    do: exported from nfs_server_host, /home mounted on cluster_hosts slurmctld,
    slurmd and login, /vref-work (where vref runs jobs, with a 1777 directory for
    this cluster) on slurmd and login. Before /home is mounted over a machine's
    own, local users' SSH keys are copied to /etc/ssh/authorized_keys, so SSH as
    ssh_user keeps working. Destroy unmounts and keeps the data.
  EOT
  type        = bool
  default     = false
}

variable "nfs_server_host" {
  description = "The machine that exports the shared storage, reached like host. Empty means monitoring_host."
  type        = string
  default     = ""
}

variable "nfs_export_root" {
  description = "Where the NFS server keeps the shared directories (home and vref-work under it)."
  type        = string
  default     = "/srv/vantage"

  validation {
    condition     = can(regex("^/[A-Za-z0-9._/-]+$", var.nfs_export_root))
    error_message = "nfs_export_root must be an absolute path."
  }
}

variable "vref_work_root" {
  description = "Where vref runs jobs on the compute nodes: vref-api names the directory <root>/<client_id>/<submission>, with /vref-work as its root, so change it only together with vref-api. Shared with install_shared_storage."
  type        = string
  default     = "/vref-work"

  validation {
    condition     = can(regex("^/[A-Za-z0-9._/-]+$", var.vref_work_root))
    error_message = "vref_work_root must be an absolute path."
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

variable "grafana_reconciler_mode" {
  description = "On the monitoring host, keep Python alone (off), prepare the LDAP reconciler for read-only review (plan), or hand Grafana writes to Go (apply)."
  type        = string
  default     = "off"
  validation {
    condition     = contains(["off", "plan", "apply"], var.grafana_reconciler_mode)
    error_message = "Choose off, plan or apply."
  }
}

variable "grafana_reconciler_prune" {
  description = "Allow the LDAP reconciler to prune removed members and teams."
  type        = bool
  default     = false
}

variable "grafana_reconciler_version" {
  description = "Artifact release for the standalone Grafana reconciler."
  type        = string
  default     = "0.1.1"
  validation {
    condition     = can(regex("^(latest|[0-9]+[.][0-9]+([.][0-9]+)?)$", var.grafana_reconciler_version))
    error_message = "Use a version, release line or latest."
  }
}
