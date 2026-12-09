# The proof that one terraform apply makes a real Slurm take Vantage user
# tokens, on the VM tests/prepare_slurm.sh set up. Test use only: the agents
# are stubs from the stub CDN, Slurm is real. See `just prove-slurm-jwt`.
# Set TF_VAR_host, TF_VAR_ssh_port, TF_VAR_ssh_user and TF_VAR_ssh_private_key.
variable "host" { type = string }
variable "ssh_port" { type = number }
variable "ssh_user" { type = string }
variable "ssh_private_key" {
  type      = string
  sensitive = true
}

module "agents" {
  source = "../../"

  host            = var.host
  ssh_port        = var.ssh_port
  ssh_user        = var.ssh_user
  ssh_private_key = var.ssh_private_key

  client_id            = "proof-f007be17-2786-4577-aa91-c3836447feea"
  client_secret        = "proof-secret"
  oidc_base_url        = "http://127.0.0.1:8099"
  artifacts_url        = "http://127.0.0.1:8099"
  api_base_url         = "https://api.example.test"
  ldap_url             = "ldaps://ldap.example.test"
  ldap_organization_id = "org-123"
  ldap_bind_password   = "bind-password"
  vref_api_url         = "https://vref.example.test"
  slurmrestd_url       = "http://127.0.0.1:6820"

  install_tunnel      = true
  vantage_url         = "https://app.example.test"
  configure_slurm_jwt = true
}
