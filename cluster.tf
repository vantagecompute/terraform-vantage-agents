# The cluster's other machines: SSSD everywhere, shared storage, the monitoring
# machine (Prometheus, Grafana, Loki, InfluxDB), the exporters and job log
# collectors, and the Slurm settings they need. Everything the Juju bundle gives
# a cluster beyond the agents in main.tf.
#
# Each per-machine piece is one instance of a generic resource, keyed
# "<component>@<address>" (SSSD on host alone is "sssd@primary"). The instance
# uploads one file, a script that unpacks the component's files and runs its
# install script as root. Three phases, each one resource, run in order:
#   servers   the NFS server and the monitoring machine
#   nodes     SSSD, NFS mounts, exporters, job log collectors
#   settings  the Slurm settings, once everything they point at is up
# with an uninstall twin per phase, destroyed in the opposite order.

locals {
  ch          = var.cluster_hosts
  cluster_all = distinct(concat(local.ch.slurmctld, local.ch.slurmdbd, local.ch.slurmd, local.ch.login, local.ch.slurmrestd))
  mon         = var.install_observability ? var.monitoring_host : ""
  nfs_server  = var.install_shared_storage ? (var.nfs_server_host != "" ? var.nfs_server_host : var.monitoring_host) : ""

  # Every other machine, by its address, which must be known at plan time (it
  # names the resources). host is not compared with them, as it may not be:
  # list host in cluster_hosts too (as login or slurmrestd) for it to get SSSD, the
  # node exporter and the shared storage.
  known = distinct(compact(concat(local.cluster_all, [local.mon, local.nfs_server])))
  # An address as it goes in host:port.
  hp = { for h in local.known : h => can(regex(":", h)) ? "[${h}]" : h }

  # Where each piece goes. SSSD keeps its old place on host alone when
  # cluster_hosts is not given.
  sssd_nodes      = !var.install_sssd ? {} : length(local.cluster_all) > 0 ? { for h in local.cluster_all : "sssd@${h}" => h } : { "sssd@primary" = var.host }
  exporter_hosts  = var.install_observability ? local.known : []
  slurmd_hosts    = var.install_observability ? local.ch.slurmd : []
  collector_hosts = var.install_observability && var.collect_job_logs ? local.ch.slurmd : []
  alloc_hosts     = var.install_observability ? slice(local.ch.slurmctld, 0, min(1, length(local.ch.slurmctld))) : []
  settings_hosts  = var.install_observability ? local.ch.slurmctld : []
  # The bundle's mounts: /home on slurmctld, slurmd and login; /vref-work on slurmd and login.
  nfs_mounts = var.install_shared_storage ? {
    for h in distinct(concat(local.ch.slurmctld, local.ch.slurmd, local.ch.login)) : h => join(" ", concat(
      ["home"],
      contains(concat(local.ch.slurmd, local.ch.login), h) ? ["vref-work"] : [],
    ))
  } : {}

  # ---- Pinned downloads ---------------------------------------------------------
  prometheus_version = "2.53.5"
  prometheus_url     = "https://github.com/prometheus/prometheus/releases/download/v2.53.5/prometheus-2.53.5.linux-amd64.tar.gz"
  prometheus_sha256  = "456eb31530484d181e860e329fa0c6628e79eb388fac670cdeb4fa5d57c74ed9"
  loki_version       = "3.7.11"
  loki_url           = "https://github.com/grafana/loki/releases/download/v3.7.11/loki-linux-amd64.zip"
  loki_sha256        = "85063c20203a7c1f24c2eaab3b057ae088a849118a1ee7828351785ce195af79"
  vector_version     = "0.63.0"
  vector_url         = "https://github.com/vectordotdev/vector/releases/download/v0.63.0/vector-0.63.0-x86_64-unknown-linux-gnu.tar.gz"
  vector_sha256      = "f55cdc13e8e1f6930ba7e812d7791e0aa443a4caf7e5d830eec4051030d4a52c"
  influxdb_version   = "1.12.4-1"
  influxdb_url       = "https://repos.influxdata.com/debian/packages/influxdb_1.12.4-1_amd64.deb"
  influxdb_sha256    = "39362452cfd9584603e96c185d88b561fa45bc7078e5dbef3a3311b81c45cb5b"

  # ---- Values shared between machines ---------------------------------------------
  relay_socket  = "/run/vantage-relay-io/relay-io.sock"
  influx_db     = "vantage_profiling"
  receiver_port = 9880
  # Secrets two machines must agree on, derived from the client secret so the
  # module needs no provider to keep them: they change when it is rotated.
  log_push_password       = sha256("terraform-vantage-agents log push:${var.client_secret}")
  influx_slurm_password   = sha256("terraform-vantage-agents influx slurm:${var.client_secret}")
  influx_grafana_password = sha256("terraform-vantage-agents influx grafana:${var.client_secret}")

  grafana_external_url  = local.vantage_env != "" ? "https://${var.client_id}.clusters.${local.vantage_env}/grafana/" : ""
  grafana_external_host = local.vantage_env != "" ? "${var.client_id}.clusters.${local.vantage_env}" : ""
  dashboards_dir        = "/var/lib/vantage-agents-dashboards"
  # Where an older version provisioned the job logs dashboard (General); the
  # team sync now files it with the cluster's other boards.
  old_job_logs_dashboard_dir = "/var/lib/vantage-agents-job-logs-dashboard"
  # Between Grafana's Loki data source and Loki: picks each user's tenant from
  # the identity token Grafana signs (files/loki_gate.py).
  loki_gate_port = 3101
  # The tenants the receiver has written to, one file each, for the gate.
  log_tenants_dir = "/var/lib/vantage-log-tenants"

  # ---- Rendered settings ------------------------------------------------------------
  strip_port = [{ source_labels = ["__address__"], regex = "(.*):\\d+", target_label = "instance", replacement = "$${1}" }]
  prometheus_yml = local.mon == "" ? "" : yamlencode(merge(
    {
      global = { scrape_interval = var.scrape_interval, evaluation_interval = var.scrape_interval }
      scrape_configs = concat(
        [for p in ["jobs", "nodes", "partitions", "scheduler", "jobs-users-accts"] : {
          job_name       = "slurm-${p}"
          metrics_path   = "/metrics/${p}"
          static_configs = [{ targets = [for h in local.ch.slurmctld : "${local.hp[h]}:6817"] }]
        }],
        [{
          job_name        = "node"
          static_configs  = [{ targets = [for h in local.exporter_hosts : "${local.hp[h]}:9100"] }]
          relabel_configs = local.strip_port
        }],
        length(local.slurmd_hosts) == 0 ? [] : [{
          job_name        = "slurm-job"
          static_configs  = [{ targets = [for h in local.slurmd_hosts : "${local.hp[h]}:9798"] }]
          relabel_configs = local.strip_port
        }],
        length(local.alloc_hosts) == 0 ? [] : [{
          job_name       = "slurm-alloc"
          static_configs = [{ targets = [for h in local.alloc_hosts : "${local.hp[h]}:9799"] }]
        }],
      )
      rule_files = ["/etc/prometheus/rules/*.yml"]
    },
    var.metering ? {
      remote_write = [{
        name = "vantage-metering"
        url  = "${local.api_base_url}/metering/v1/write"
        oauth2 = {
          client_id          = var.client_id
          client_secret_file = "/etc/prometheus/metering-client-secret"
          token_url          = "${local.oidc_issuer}${local.token_path}"
        }
        write_relabel_configs = [{
          source_labels = ["__name__"]
          action        = "keep"
          regex = join("|", [
            "slurm_node_cpus", "slurm_node_gpus", "slurm_node_cpus_alloc", "slurm_node_gpus_alloc",
            "slurm_user_jobs_cpus_alloc", "slurm_user_jobs_gpus_alloc", "slurm_user_jobs_memory_alloc",
            "slurm_account_jobs_cpus_alloc", "slurm_account_jobs_gpus_alloc", "slurm_account_jobs_memory_alloc",
            "vantage_slurm_account_team_info", "vantage_slurm_alloc_cpus", "vantage_slurm_alloc_gpus", "vantage_slurm_alloc_up",
          ])
        }]
      }]
    } : {},
  ))

  # Where a Grafana grant lives in a Vantage token, as vdeployer and the charm read it.
  grafana_roles = "(resource_access.\"${var.client_id}\".application_roles || `[]`)"
  grafana_env = join("\n", concat(
    [
      "GF_SERVER_HTTP_ADDR=@ADDR@",
      "GF_SERVER_HTTP_PORT=3000",
      # The auth proxy strips /grafana before it passes a request on.
      "GF_SERVER_SERVE_FROM_SUB_PATH=false",
      "GF_SERVER_ROOT_URL=${local.grafana_external_url != "" ? local.grafana_external_url : "%(protocol)s://%(domain)s/grafana/"}",
      # The auth proxy cannot carry WebSockets, and mislabels gzipped bodies.
      "GF_SERVER_ENABLE_GZIP=false",
      "GF_LIVE_MAX_CONNECTIONS=0",
      "GF_SECURITY_COOKIE_SAMESITE=none",
      "GF_SECURITY_COOKIE_SECURE=true",
      "GF_SECURITY_ALLOW_EMBEDDING=true",
      "GF_SECURITY_DISABLE_BRUTE_FORCE_LOGIN_PROTECTION=true",
      "GF_AUTH_ANONYMOUS_ENABLED=false",
      "GF_AUTH_DISABLE_LOGIN_FORM=true",
      "GF_AUTH_PROXY_ENABLED=false",
      # Grafana checks the Vantage token itself, against the realm's keys.
      "GF_AUTH_JWT_ENABLED=true",
      "GF_AUTH_JWT_HEADER_NAME=X-JWT-Assertion",
      "GF_AUTH_JWT_URL_LOGIN=true",
      "GF_AUTH_JWT_JWK_SET_URL=${local.jwks_url}",
      "GF_AUTH_JWT_CACHE_TTL=60m",
      "GF_AUTH_JWT_USERNAME_CLAIM=preferred_username",
      "GF_AUTH_JWT_EMAIL_CLAIM=email",
      "GF_AUTH_JWT_AUTO_SIGN_UP=true",
      "GF_AUTH_JWT_ROLE_ATTRIBUTE_STRICT=true",
      "GF_AUTH_JWT_ROLE_ATTRIBUTE_PATH=contains(${local.grafana_roles}, 'grafana:admin') && 'GrafanaAdmin' || contains(${local.grafana_roles}, 'grafana:write') && 'Editor' || contains(${local.grafana_roles}, 'grafana:read') && 'Viewer' || ''",
      "GF_AUTH_JWT_ALLOW_ASSIGN_GRAFANA_ADMIN=true",
      "GF_AUTH_JWT_EXPECT_CLAIMS=${jsonencode({ aud = var.client_id, iss = local.oidc_issuer })}",
      "GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=${local.dashboards_dir}/cluster_overview.json",
      "GF_ANALYTICS_REPORTING_ENABLED=false",
      "GF_ANALYTICS_CHECK_FOR_UPDATES=false",
    ],
    local.grafana_external_host != "" ? [
      "GF_SERVER_DOMAIN=${local.grafana_external_host}",
      "GF_SECURITY_CSRF_TRUSTED_ORIGINS=${local.grafana_external_host}",
    ] : [],
  ))

  grafana_datasources = yamlencode({
    apiVersion = 1
    datasources = concat(
      [{
        name = "prometheus", uid = "prometheus", type = "prometheus", access = "proxy"
        url  = "http://127.0.0.1:9090", isDefault = true, editable = false
      }],
      var.job_profiling ? [{
        name      = "influxdb", uid = "influxdb", type = "influxdb", access = "proxy"
        url       = "http://127.0.0.1:8086", database = local.influx_db, user = "grafana"
        isDefault = false, editable = false
        # Floor $__interval at 10 s: profiling samples arrive 10 to 30 s apart.
        jsonData       = { httpMode = "POST", timeInterval = "10s" }
        secureJsonData = { password = local.influx_grafana_password }
      }] : [],
      # Through the gate, never Loki itself: the gate picks the tenants.
      var.collect_job_logs ? [{
        name = "loki", uid = "loki", type = "loki", access = "proxy"
        url  = "http://127.0.0.1:${local.loki_gate_port}", isDefault = false, editable = false
        # The gate refuses Loki's ruler API: no data-source-managed alerts.
        jsonData = { maxLines = 5000, manageAlerts = false }
      }] : [],
    )
    # A feature switched off takes its data source with it: Grafana keeps one
    # that is only left out of the file.
    deleteDatasources = concat(
      var.job_profiling ? [] : [{ name = "influxdb", orgId = 1 }],
      var.collect_job_logs ? [] : [{ name = "loki", orgId = 1 }],
    )
  })

  grafana_dashboard_provider = yamlencode({
    apiVersion = 1
    providers = [
      {
        name            = "vantage-slurm", type = "file", folder = "Administrator", folderUid = "vantage-administrator"
        disableDeletion = false, allowUiUpdates = true
        options         = { path = local.dashboards_dir, foldersFromFilesStructure = false }
      },
    ]
  })

  dashboards = merge(
    {
      for f in fileset("${path.module}/files/grafana/dashboards", "*.json") :
      "dashboards/${f}" => file("${path.module}/files/grafana/dashboards/${f}")
      if var.job_profiling || f != "job_profiling.json"
    },
    # The team sync publishes the job logs board with the cluster's other boards.
    # Without it there is no owner team, and the board goes where vdeployer files
    # a cluster with no owner: the Administrator folder. Named as the sync names
    # it (the client id without its organization id), so its uid is the same
    # either way; without its link to Cluster Logging, which only the sync
    # publishes; and left out when that uid is longer than Grafana takes, as the
    # sync leaves it out.
    var.collect_job_logs && !var.grafana_teams_sync && length("slurm-${local.board_cluster}-job-logs") <= 40 ? {
      "dashboards/slurm_job_logs.json" = jsonencode(merge(
        jsondecode(replace(
          file("${path.module}/files/grafana_teams/dashboards/job-logs.json"),
          "__CLUSTER__", trim(jsonencode(local.board_cluster), "\""),
        )),
        { links = [] },
      ))
    } : {},
  )
  # The sync's cluster_name_from_client_id: the client id without a trailing organization id.
  board_cluster = try(
    regex("^(.+)-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$", trimspace(var.client_id))[0],
    trimspace(var.client_id),
  )

  # One tenant per Slurm user: the receiver writes each record to its user's
  # tenant, and the gate lets Grafana read a user's own or, for admins, all.
  loki_yaml = yamlencode({
    auth_enabled = true
    server = {
      http_listen_address = "127.0.0.1", http_listen_port = 3100
      grpc_listen_address = "127.0.0.1", grpc_listen_port = 9096, log_level = "info"
    }
    common = {
      instance_addr      = "127.0.0.1"
      path_prefix        = "/var/lib/loki"
      storage            = { filesystem = { chunks_directory = "/var/lib/loki/chunks", rules_directory = "/var/lib/loki/rules" } }
      replication_factor = 1
      ring               = { kvstore = { store = "inmemory" } }
    }
    schema_config = { configs = [{
      from  = "2026-01-01", store = "tsdb", object_store = "filesystem", schema = "v13"
      index = { prefix = "index_", period = "24h" }
    }] }
    # Job output has no log levels; Loki would guess them from the text.
    limits_config = { allow_structured_metadata = true, discover_log_levels = false, retention_period = "${var.job_log_retention_days * 24}h" }
    compactor     = { working_directory = "/var/lib/loki/compactor", retention_enabled = true, delete_request_store = "filesystem" }
    # An admin's query reads every tenant at once ("a|b|c").
    querier   = { multi_tenant_queries_enabled = true }
    analytics = { reporting_enabled = false }
  })

  log_receiver_yaml = yamlencode({
    data_dir = "/var/lib/vantage-log-receiver"
    sources = { nodes = {
      type     = "http_server"
      address  = "@ADDR@:${local.receiver_port}"
      auth     = { strategy = "basic", username = "relay", password = local.log_push_password }
      decoding = { codec = "json" }
      framing  = { method = "newline_delimited" }
    } }
    transforms = {
      shape = {
        type          = "remap"
        inputs        = ["nodes"]
        drop_on_error = true
        source        = file("${path.module}/files/vector/receiver.vrl")
      }
      # A job's partition and account onto its output lines.
      jobs = {
        type    = "lua"
        version = "2"
        inputs  = ["shape"]
        source  = file("${path.module}/files/vector/receiver_jobs.lua")
        hooks   = { init = "init", process = "process" }
        timers  = [{ interval_seconds = 60, handler = "forget" }]
      }
      # The name of each tenant, the first time it comes by, for the gate's
      # list of what an admin reads. Only the name: never a job's output.
      tenant_names = {
        type   = "remap"
        inputs = ["shape"]
        source = ". = { \"tenant_user\": .tenant_user, \"message\": \"slurm-\" + string!(.tenant_user) }"
      }
      tenant_first = {
        type   = "dedupe"
        inputs = ["tenant_names"]
        fields = { match = ["tenant_user"] }
        cache  = { num_events = 100000 }
      }
    }
    sinks = {
      tenants = {
        type     = "file"
        inputs   = ["tenant_first"]
        path     = "${local.log_tenants_dir}/slurm-{{ tenant_user }}"
        encoding = { codec = "text" }
      }
      loki = {
        type     = "loki"
        inputs   = ["jobs"]
        endpoint = "http://127.0.0.1:3100"
        # A fixed prefix: Vector refuses a template made of event fields alone.
        tenant_id = "slurm-{{ tenant_user }}"
        encoding  = { codec = "text" }
        labels = {
          service_name    = "slurm-jobs"
          cluster         = "{{ cluster }}"
          node            = "{{ node }}"
          slurm_component = "{{ component }}"
          slurm_stream    = "{{ stream }}"
          # One value per tenant: no more streams than without it.
          slurm_user = "{{ tenant_user }}"
        }
        # Each field the record has, as slurm_<name>; an absent one is left out.
        structured_metadata = { "slurm_*" = "{{ meta }}" }
        out_of_order_action = "accept"
        buffer              = { type = "disk", max_size = 268435488, when_full = "block" }
      }
    }
  })

  relay_collector_yaml = yamlencode({
    data_dir = "/var/lib/vantage-relay-io"
    sources = { relay = {
      type             = "socket"
      mode             = "unix_datagram"
      path             = local.relay_socket
      socket_file_mode = 384 # 0600: only root (slurmd, slurmstepd) may send
      host_key         = ""
      decoding         = { codec = "json" }
    } }
    transforms = { flat = {
      type          = "remap"
      inputs        = ["relay"]
      drop_on_error = true
      source        = file("${path.module}/files/vector/collector.vrl")
    } }
    sinks = { receiver = {
      type        = "http"
      inputs      = ["flat"]
      uri         = local.mon == "" ? "" : "http://${local.hp[local.mon]}:${local.receiver_port}/"
      method      = "post"
      encoding    = { codec = "json" }
      framing     = { method = "newline_delimited" }
      auth        = { strategy = "basic", user = "relay", password = local.log_push_password }
      buffer      = { type = "disk", max_size = 268435488, when_full = "block" }
      healthcheck = { enabled = false }
    } }
  })

  influxdb_conf = <<-EOT
    # Managed by Terraform (module terraform-vantage-agents). Changes are overwritten.
    reporting-disabled = true
    [meta]
      dir = "/var/lib/influxdb/meta"
    [data]
      dir = "/var/lib/influxdb/data"
      wal-dir = "/var/lib/influxdb/wal"
    [http]
      # Slurm's profiling plugin writes from every compute node; Grafana and
      # the install script use the loopback. Every request must authenticate.
      bind-address = ":8086"
      auth-enabled = true
      log-enabled = false
  EOT

  grafana_teams_env = <<-EOT
    GRAFANA_TEAMS_GRAFANA_URL=http://@ADDR@:3000
    GRAFANA_TEAMS_TOKEN_URL=${local.oidc_issuer}${local.token_path}
    GRAFANA_TEAMS_GRAPHQL_URL=${local.api_base_url}/teams/graphql
    GRAFANA_TEAMS_CLIENT_ID=${var.client_id}
    GRAFANA_TEAMS_CLIENT_SECRET=${var.client_secret}
    GRAFANA_TEAMS_ADMIN_PASSWORD_FILE=${local.state_dir}/monitoring/grafana-admin-password
    GRAFANA_TEAMS_STATE_DIR=/var/lib/vantage-grafana-teams
    GRAFANA_TEAMS_PROM_RULES_FILE=/etc/prometheus/rules/vantage-slurm-account-teams.yml
    GRAFANA_TEAMS_PROM_RELOAD_URL=http://127.0.0.1:9090/-/reload
    GRAFANA_TEAMS_RECONCILER_MODE=${var.grafana_reconciler_mode}
    GRAFANA_TEAMS_OWNER_TEAM=${var.grafana_owner_team}
  EOT

  # What slurm_settings.py sets on each slurmctld machine.
  slurm_settings = jsonencode(concat(
    [{ key = "MetricsType", where = "conf", value = "metrics/openmetrics" }],
    var.collect_job_logs ? [
      { key = "RelayIOPlugin", where = "conf", value = "relay_io/uds_json" },
      { key = "RelayIODefaultEnabled", where = "conf", value = "yes" },
      { key = "RelayIOParameters", where = "conf", value = "socket=${local.relay_socket}" },
    ] : [],
    var.job_profiling && local.mon != "" ? [
      { key = "AcctGatherProfileType", where = "conf", value = "acct_gather_profile/influxdb" },
      { key = "ProfileInfluxDBHost", where = "acct", value = "${local.hp[local.mon]}:8086" },
      { key = "ProfileInfluxDBDatabase", where = "acct", value = local.influx_db },
      { key = "ProfileInfluxDBRTPolicy", where = "acct", value = "vantage" },
      { key = "ProfileInfluxDBUser", where = "acct", value = "slurm" },
      { key = "ProfileInfluxDBPass", where = "acct", value = local.influx_slurm_password },
      { key = "ProfileInfluxDBDefault", where = "acct", value = "All" },
    ] : [],
  ))

  # ---- Components ---------------------------------------------------------------------
  # Settings every component on another machine gets: no credentials.
  node_env = {
    STATE_DIR   = local.state_dir
    STAGING_DIR = local.staging_dir
    LOCK_FILE   = local.lock_file
    ARCH        = local.arch
    SLURM_USER  = var.slurm_user
  }
  vector_env = {
    VECTOR_VERSION = local.vector_version
    VECTOR_URL     = local.vector_url
    VECTOR_SHA256  = local.vector_sha256
  }

  # component => { script, env, files } for one machine (h).
  component_spec = {
    sssd = {
      script = "sssd.sh"
      env    = { SSSD_DOMAIN = local.sssd_domain }
      files  = { "sssd.conf" = local.sssd_conf }
    }
    nfs-server = {
      script = "nfs_server.sh"
      env = {
        NFS_ROOT    = var.nfs_export_root
        NFS_CLIENTS = join(" ", keys(local.nfs_mounts))
        CLUSTER_ID  = var.client_id
      }
      files = {}
    }
    node-exporter  = { script = "node_exporter.sh", env = {}, files = {} }
    job-exporter   = { script = "job_exporter.sh", env = {}, files = { "slurm-job-exporter.py" = file("${path.module}/files/slurm-job-exporter.py") } }
    alloc-exporter = { script = "alloc_exporter.sh", env = {}, files = { "vantage_slurm_alloc_exporter.py" = file("${path.module}/files/vantage_slurm_alloc_exporter.py") } }
    relay-collector = {
      script = "relay_collector.sh"
      env    = merge(local.vector_env, { RELAY_SOCKET = local.relay_socket })
      files  = { "relay-collector.yaml" = local.relay_collector_yaml }
    }
    slurm-settings = {
      script = "slurm_settings.sh"
      env    = {}
      files = {
        "settings.json"     = local.slurm_settings
        "slurm_jwt.py"      = file("${path.module}/scripts/slurm_jwt.py")
        "slurm_settings.py" = file("${path.module}/scripts/slurm_settings.py")
      }
    }
    monitoring = {
      script = "monitoring.sh"
      env = merge(local.vector_env, {
        CLIENT_SECRET              = var.client_secret
        PROMETHEUS_VERSION         = local.prometheus_version
        PROMETHEUS_URL             = local.prometheus_url
        PROMETHEUS_SHA256          = local.prometheus_sha256
        PROMETHEUS_RETENTION       = "${var.metrics_retention_days}d"
        LOKI_VERSION               = local.loki_version
        LOKI_URL                   = local.loki_url
        LOKI_SHA256                = local.loki_sha256
        INFLUXDB_VERSION           = local.influxdb_version
        INFLUXDB_URL               = local.influxdb_url
        INFLUXDB_SHA256            = local.influxdb_sha256
        INFLUX_DATABASE            = local.influx_db
        INFLUX_SLURM_PASSWORD      = local.influx_slurm_password
        INFLUX_GRAFANA_PASSWORD    = local.influx_grafana_password
        PROFILING_RETENTION_DAYS   = tostring(var.job_profiling_retention_days)
        GRAFANA_VERSION            = var.grafana_version
        COLLECT_JOB_LOGS           = tostring(var.collect_job_logs)
        LOKI_GATE_PORT             = tostring(local.loki_gate_port)
        LOG_TENANTS_DIR            = local.log_tenants_dir
        OLD_JOB_LOGS_DIR           = local.old_job_logs_dashboard_dir
        JOB_PROFILING              = tostring(var.job_profiling)
        METERING                   = tostring(var.metering)
        TEAMS_SYNC                 = tostring(var.grafana_teams_sync)
        GRAFANA_RECONCILER_MODE    = var.grafana_reconciler_mode
        GRAFANA_RECONCILER_VERSION = var.grafana_reconciler_version
        ARTIFACTS_URL              = var.artifacts_url
        CLIENT_ID                  = var.client_id
        OIDC_ISSUER                = local.oidc_issuer
        TOKEN_PATH                 = local.token_path
      })
      files = merge(
        {
          "prometheus.yml"          = local.prometheus_yml
          "grafana.env"             = local.grafana_env
          "datasources.yaml"        = local.grafana_datasources
          "dashboard-provider.yaml" = local.grafana_dashboard_provider
        },
        local.dashboards,
        var.collect_job_logs ? {
          "loki.yaml"         = local.loki_yaml
          "log-receiver.yaml" = local.log_receiver_yaml
          "loki_gate.py"      = file("${path.module}/files/loki_gate.py")
        } : {},
        var.job_profiling ? { "influxdb.conf" = local.influxdb_conf } : {},
        var.grafana_reconciler_mode != "off" ? {
          "vantage-grafana-reconciler.service" = file("${path.module}/files/vantage-grafana-reconciler.service")
          "ldap-password"                      = var.ldap_bind_password
          "reconciler.json" = jsonencode({
            apiVersion = "vantage.io/v1alpha1"
            kind       = "GrafanaReconcilerConfig"
            grafana    = { url = "http://@ADDR@:3000", target = "on-prem", tokenFile = "token" }
            ldap = {
              url            = var.ldap_url
              organizationDN = local.sssd_search_base
              bindDN         = local.sssd_bind_dn
              passwordFile   = "password"
              clusterIDs     = [var.client_id]
            }
            dashboards = { sources = [{ type = "filesystem", directory = "/etc/vantage/grafana-reconciler/dashboards" }] }
            sync       = { pruneMembers = var.grafana_reconciler_prune, pruneRemovedTeams = var.grafana_reconciler_prune }
          })
        } : {},
        var.grafana_teams_sync ? merge(
          { "grafana-teams.env" = local.grafana_teams_env },
          # What monitoring.sh installs: never a __pycache__ a local test run left.
          { for f in setunion(fileset("${path.module}/files/grafana_teams", "*.py"), fileset("${path.module}/files/grafana_teams", "dashboards/*")) : "grafana_teams/${f}" => file("${path.module}/files/grafana_teams/${f}") },
        ) : {},
      )
    }
  }

  # The NFS client differs per machine (which mounts).
  nfs_client_spec = {
    for h, mounts in local.nfs_mounts : h => {
      script = "nfs_client.sh"
      env = {
        NFS_SERVER     = local.nfs_server
        NFS_ROOT       = var.nfs_export_root
        MOUNTS         = mounts
        VREF_WORK_ROOT = var.vref_work_root
      }
      files = {}
    }
  }

  # Instances per phase: key => { component, host }. Not sensitive, so usable in for_each.
  phase_servers = merge(
    local.nfs_server != "" ? { "nfs-server@${local.nfs_server}" = { component = "nfs-server", host = local.nfs_server } } : {},
    local.mon != "" ? { "monitoring@${local.mon}" = { component = "monitoring", host = local.mon } } : {},
  )
  phase_nodes = merge(
    { for k, h in local.sssd_nodes : k => { component = "sssd", host = h } },
    { for h in keys(local.nfs_mounts) : "nfs-client@${h}" => { component = "nfs-client", host = h } },
    { for h in local.exporter_hosts : "node-exporter@${h}" => { component = "node-exporter", host = h } },
    { for h in local.slurmd_hosts : "job-exporter@${h}" => { component = "job-exporter", host = h } },
    { for h in local.alloc_hosts : "alloc-exporter@${h}" => { component = "alloc-exporter", host = h } },
    { for h in local.collector_hosts : "relay-collector@${h}" => { component = "relay-collector", host = h } },
  )
  phase_settings = { for h in local.settings_hosts : "slurm-settings@${h}" => { component = "slurm-settings", host = h } }

  instances = merge(local.phase_servers, local.phase_nodes, local.phase_settings)

  # The one file each instance uploads.
  payload = {
    for key, inst in local.instances : key => templatefile("${path.module}/templates/pack.sh.tftpl", {
      script = (inst.component == "nfs-client" ? local.nfs_client_spec[inst.host] : local.component_spec[inst.component]).script
      files = {
        for name, content in merge(
          {
            "lib.sh" = file("${path.module}/scripts/lib.sh")
            "install.env" = templatefile("${path.module}/templates/install.env.tftpl", {
              settings = {
                for n, v in merge(local.node_env, (inst.component == "nfs-client" ? local.nfs_client_spec[inst.host] : local.component_spec[inst.component]).env) :
                n => "'${replace(v, "'", "'\\''")}'"
              }
            })
          },
          { (inst.component == "nfs-client" ? local.nfs_client_spec[inst.host] : local.component_spec[inst.component]).script = file("${path.module}/scripts/${(inst.component == "nfs-client" ? local.nfs_client_spec[inst.host] : local.component_spec[inst.component]).script}") },
          (inst.component == "nfs-client" ? local.nfs_client_spec[inst.host] : local.component_spec[inst.component]).files,
        ) : name => base64encode(content)
      }
    })
  }
}

# ---- Install --------------------------------------------------------------------------

resource "terraform_data" "servers" {
  for_each   = local.phase_servers
  depends_on = [terraform_data.uninstall_servers]

  triggers_replace = [each.value.host, sha256(local.payload[each.key])]

  lifecycle {
    precondition {
      condition     = !var.install_observability || (var.monitoring_host != "" && length(var.cluster_hosts.slurmctld) > 0)
      error_message = "install_observability needs monitoring_host and cluster_hosts.slurmctld (Prometheus scrapes slurmctld)."
    }
    precondition {
      condition     = !var.install_observability || startswith(var.oidc_base_url, "https://")
      error_message = "install_observability needs an https oidc_base_url: Grafana checks Vantage tokens against the realm's keys and refuses to start with an http key URL."
    }
    precondition {
      condition     = !var.install_shared_storage || local.nfs_server != ""
      error_message = "install_shared_storage needs nfs_server_host, or monitoring_host to serve from."
    }
  }

  connection {
    type        = "ssh"
    host        = each.value.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf /tmp/vantage-agents-${each.value.component}", "mkdir -m 0700 /tmp/vantage-agents-${each.value.component}"]
  }
  provisioner "file" {
    content     = local.payload[each.key]
    destination = "/tmp/vantage-agents-${each.value.component}/pack.sh"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "/tmp/vantage-agents-${each.value.component}/pack.sh", "/tmp/vantage-agents-${each.value.component}/pack.sh")]
  }
}

resource "terraform_data" "nodes" {
  for_each   = local.phase_nodes
  depends_on = [terraform_data.servers, terraform_data.uninstall_nodes]

  triggers_replace = [each.value.host, sha256(local.payload[each.key])]

  lifecycle {
    precondition {
      condition     = !var.collect_job_logs || var.install_observability
      error_message = "collect_job_logs needs install_observability: the logs go to the monitoring machine."
    }
    precondition {
      condition     = !var.job_profiling || var.install_observability
      error_message = "job_profiling needs install_observability: the profiles go to the monitoring machine."
    }
  }

  connection {
    type        = "ssh"
    host        = each.value.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf /tmp/vantage-agents-${each.value.component}", "mkdir -m 0700 /tmp/vantage-agents-${each.value.component}"]
  }
  provisioner "file" {
    content     = local.payload[each.key]
    destination = "/tmp/vantage-agents-${each.value.component}/pack.sh"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "/tmp/vantage-agents-${each.value.component}/pack.sh", "/tmp/vantage-agents-${each.value.component}/pack.sh")]
  }
}

resource "terraform_data" "settings" {
  for_each   = local.phase_settings
  depends_on = [terraform_data.servers, terraform_data.nodes, terraform_data.slurm_jwt, terraform_data.uninstall_settings]

  triggers_replace = [each.value.host, sha256(local.payload[each.key])]

  connection {
    type        = "ssh"
    host        = each.value.host
    port        = var.ssh_port
    user        = var.ssh_user
    private_key = var.ssh_private_key
    agent       = false
  }

  provisioner "remote-exec" {
    inline = ["rm -rf /tmp/vantage-agents-${each.value.component}", "mkdir -m 0700 /tmp/vantage-agents-${each.value.component}"]
  }
  provisioner "file" {
    content     = local.payload[each.key]
    destination = "/tmp/vantage-agents-${each.value.component}/pack.sh"
  }
  provisioner "remote-exec" {
    inline = [format(local.run_as_root, "/tmp/vantage-agents-${each.value.component}/pack.sh", "/tmp/vantage-agents-${each.value.component}/pack.sh")]
  }
}

# ---- Uninstall -------------------------------------------------------------------------
# Destroyed in the opposite order of the phases: Slurm's settings first (so it
# stops sending to the collectors and InfluxDB), then the machines' pieces (the
# NFS mounts before the server), then the servers.

resource "terraform_data" "uninstall_servers" {
  for_each   = local.phase_servers
  depends_on = [terraform_data.uninstall_shared]

  input = {
    component  = each.value.component
    enabled    = var.uninstall_on_destroy
    connection = merge(local.connection, { host = each.value.host })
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
    inline = ["cd /; d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_nodes" {
  for_each   = local.phase_nodes
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_servers, terraform_data.uninstall_reconciler, terraform_data.uninstall_vref_agent]

  input = {
    component  = each.value.component
    enabled    = var.uninstall_on_destroy
    connection = merge(local.connection, { host = each.value.host })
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
    inline = ["cd /; d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

resource "terraform_data" "uninstall_settings" {
  for_each   = local.phase_settings
  depends_on = [terraform_data.uninstall_shared, terraform_data.uninstall_servers, terraform_data.uninstall_nodes]

  input = {
    component  = each.value.component
    enabled    = var.uninstall_on_destroy
    connection = merge(local.connection, { host = each.value.host })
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
    inline = ["cd /; d=/tmp/vantage-agents-uninstall-${self.input.component}; mode=; [ '${self.input.enabled}' = true ] || mode=forget; if [ \"$(id -u)\" -eq 0 ]; then flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; else sudo -n flock /run/terraform-vantage-agents.lock bash $d/uninstall.sh ${self.input.component} $mode; fi; rc=$?; rm -rf $d; exit $rc"]
  }
}

# SSSD used to be one instance on host.
moved {
  from = terraform_data.sssd[0]
  to   = terraform_data.nodes["sssd@primary"]
}

moved {
  from = terraform_data.uninstall_sssd[0]
  to   = terraform_data.uninstall_nodes["sssd@primary"]
}
