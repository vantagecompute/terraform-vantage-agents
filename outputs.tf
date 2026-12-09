output "installed_components" {
  description = "The components this module installed or kept in place."
  value = concat(
    ["slurm-accounts-reconciler"],
    var.install_vref_agent ? ["vref-agent"] : [],
    var.install_sssd ? ["sssd"] : [],
    var.install_tunnel ? ["vantage-auth-proxy", "vantage-tunnel-client"] : [],
    var.install_presence_agent ? ["cluster-presence-agent"] : [],
  )
}

output "slurm_jwt_hosts" {
  description = "The machines whose slurmctld and slurmdbd accept Vantage user tokens through this module (configure_slurm_jwt)."
  value       = sort(values(local.slurm_jwt_hosts))
}

output "proxy_url" {
  description = "Where Vantage reaches this cluster's slurmrestd through the tunnel, when install_tunnel is true."
  value       = var.install_tunnel ? "https://${var.client_id}.clusters.${local.vantage_env}/slurm-api/${local.cluster_name}/" : null
}
