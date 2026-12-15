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

output "cluster_components" {
  precondition {
    condition     = var.grafana_reconciler_mode == "off" || (var.install_observability && var.grafana_teams_sync && startswith(var.ldap_url, "ldaps://"))
    error_message = "The Grafana reconciler requires install_observability, grafana_teams_sync and an ldaps:// endpoint."
  }

  description = "What the module installed on each of the cluster's machines (cluster_hosts, monitoring_host, nfs_server_host), by address. SSSD on host alone shows as \"primary\"."
  value = {
    for h in distinct([for k, i in local.instances : k == "sssd@primary" ? "primary" : i.host]) : h => sort([
      for k, i in local.instances : i.component if(k == "sssd@primary" ? "primary" : i.host) == h
    ])
  }
}

output "grafana_url" {
  description = "Where users reach Grafana through the tunnel, with install_observability and install_tunnel."
  value       = var.install_observability && var.install_tunnel ? "https://${var.client_id}.clusters.${local.vantage_env}/grafana/" : null
}

output "slurm_jwt_hosts" {
  description = "The machines whose slurmctld and slurmdbd accept Vantage user tokens through this module (configure_slurm_jwt)."
  value       = sort(values(local.slurm_jwt_hosts))
}

output "proxy_url" {
  description = "Where Vantage reaches this cluster's slurmrestd through the tunnel, when install_tunnel is true."
  value       = var.install_tunnel ? "https://${var.client_id}.clusters.${local.vantage_env}/slurm-api/${local.cluster_name}/" : null
}
