# Applies the module against the stub CDN on a throwaway VM. Test use only.
# Set TF_VAR_host, TF_VAR_ssh_port, TF_VAR_ssh_user and TF_VAR_ssh_private_key.
variable "host" { type = string }
variable "ssh_port" { type = number }
variable "ssh_user" { type = string }
variable "ssh_private_key" {
  type      = string
  sensitive = true
}

# Unset follows the release track. The upgrade check sets it to a build that
# cannot sign its own Slurm tokens.
variable "vref_agent_version" {
  type    = string
  default = null
}

# Unset leaves the module's own defaults in force, which is what the baseline
# apply exercises. The private CA check sets both.
variable "slurmrestd_url" {
  type    = string
  default = null
}

variable "slurmrestd_tls_ca_file" {
  type    = string
  default = null
}

module "agents" {
  source = "../"

  host            = var.host
  ssh_port        = var.ssh_port
  ssh_user        = var.ssh_user
  ssh_private_key = var.ssh_private_key

  client_id            = "test-cluster-f007be17-2786-4577-aa91-c3836447feea"
  client_secret        = "a \"quoted\" \\ it's secret"
  oidc_base_url        = "http://127.0.0.1:8099"
  artifacts_url        = "http://127.0.0.1:8099"
  api_base_url         = "https://api.example.test"
  ldap_url             = "ldaps://ldap.example.test"
  ldap_organization_id = "org-123"
  ldap_bind_password   = "bind-password"
  vref_api_url         = "https://vref.example.test"
  vref_agent_version   = var.vref_agent_version

  slurmrestd_url         = var.slurmrestd_url
  slurmrestd_tls_ca_file = var.slurmrestd_tls_ca_file

  # The optional components. SSSD points at an LDAP server that does not
  # exist: sssd starts offline, which is enough to check the module's work.
  install_tunnel = true
  vantage_url    = "https://app.example.test"
  proxy_endpoints = {
    grafana = {
      prefix          = "/grafana"
      target          = "127.0.0.1:3000"
      token_header    = "X-JWT-Assertion"
      omit_cluster    = true
      browser_session = true
      application     = true
      login_param     = "auth_token"
    }
  }
  install_sssd = true
}
