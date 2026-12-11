# The cluster pieces on two throwaway VMs: a node that tests/prepare_slurm.sh
# made a Slurm machine (slurmctld, slurmdbd, the stub CDN) and a monitoring
# machine. Test use only: the agents are stubs, Slurm is Ubuntu's (no relay_io,
# so collect_job_logs is refused at the Slurm settings, and its pipeline is
# proven with datagrams). See `just prove-observability`.
# Set TF_VAR_node, TF_VAR_monitor, TF_VAR_ssh_port, TF_VAR_ssh_user and
# TF_VAR_ssh_private_key.
variable "node" { type = string }
variable "monitor" { type = string }
variable "ssh_port" { type = number }
variable "ssh_user" { type = string }
variable "ssh_private_key" {
  type      = string
  sensitive = true
}
variable "collect_job_logs" {
  type    = bool
  default = true
}

module "agents" {
  source = "../../"

  host            = var.node
  ssh_port        = var.ssh_port
  ssh_user        = var.ssh_user
  ssh_private_key = var.ssh_private_key

  client_id     = "proof-f007be17-2786-4577-aa91-c3836447feea"
  client_secret = "proof-secret"
  # https: Grafana refuses an http key URL. The stub serves both; Grafana
  # on the monitoring machine reads the realm keys from it too.
  oidc_base_url        = "https://${var.node}:8443"
  artifacts_url        = "http://127.0.0.1:8099"
  api_base_url         = "https://api.example.test"
  ldap_url             = "ldaps://ldap.example.test"
  ldap_organization_id = "org-123"
  ldap_bind_password   = "bind-password"
  vref_api_url         = "https://vref.example.test"
  slurmrestd_url       = "http://127.0.0.1:6820"

  cluster_hosts = {
    slurmctld = [var.node]
    slurmd    = [var.node]
    login     = [var.node]
  }
  install_observability  = true
  monitoring_host        = var.monitor
  collect_job_logs       = var.collect_job_logs
  job_profiling          = true
  metering               = false
  grafana_teams_sync     = false
  install_shared_storage = true
}
