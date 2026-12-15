# terraform-vantage-agents

A Terraform module that installs the Vantage agents on a Slurm node over SSH and connects it to a Vantage cluster:

- **cluster-presence-agent** reports once a minute that this cluster is alive, which is what makes it show as Connected in Vantage. It is installed last.
- **slurm-accounts-reconciler** keeps Slurm users and accounts in step with the LDAP directory of your Vantage organization.
- **vref-agent** watches job state on the cluster and reports it to vref-api. It runs as a systemd timer, makes only outbound calls, and holds no database credential.

And, when you turn them on:

- **The tunnel** (`install_tunnel`): **vantage-auth-proxy** and **vantage-tunnel-client**, which make the cluster's slurmrestd, and any other service you list in `proxy_endpoints` (Grafana, for example), reachable from Vantage. The tunnel client opens an outbound connection to Vantage and carries its requests to the auth proxy on `127.0.0.1:8888`, which checks each user's Vantage token before it passes the request on. They are configured as the `vantage-cluster-tunnel` Juju charm configures them.
- **SSSD** (`install_sssd`): user and group lookup, logins and SSH public keys from your organization's Vantage LDAP directory, configured as the `vantage-sssd` Juju charm configures it.
- **Slurm's trust in Vantage tokens** (`configure_slurm_jwt`): slurmctld and slurmdbd check each Vantage user's token, so requests through the tunnel reach Slurm instead of getting HTTP 511. See [Slurm and Vantage tokens](#slurm-and-vantage-tokens).

With all three on, one `terraform apply` takes a Slurm cluster to Connected in Vantage with its Slurm API usable from Vantage.

And on the cluster's other machines (`cluster_hosts`), what the Juju bundle gives a cluster:

- **SSSD on every machine** (`install_sssd`), the controller included, which Slurm needs to build a job's credential.
- **Monitoring** (`install_observability`): a monitoring machine of its own with Prometheus and Grafana as the `vantage-observability` charm sets them up (the Slurm dashboards, users signed in with their Vantage token, served at `/grafana` through the tunnel, the Grafana team sync and the metering push), and the exporters on each machine. See [Monitoring](#monitoring).
- **Job logs** (`collect_job_logs`): every job's output, through Slurm 26.11's own relay, in Loki and in Grafana, on the cluster's boards in its owner team's folder, where each member reads their own jobs and Grafana admins every job. See [Job logs](#job-logs).
- **Job profiling** (`job_profiling`): per-task series of every job in InfluxDB, with the Job Profiling dashboard.
- **Shared storage** (`install_shared_storage`): `/home` and `/vref-work` over NFS, as the bundle's NFS units share them. See [Shared storage](#shared-storage).

`terraform destroy` removes what the module installed and puts back what it changed. See [Removing](#removing).

This module replaces the old `vantage-agent` and `jobbergate-agent` install (snap or PyPI), which is retired. See [Upgrading from 1.x](#upgrading-from-1x).

Terraform is the optional way to provision these components. The Ansible role [`vantage_agents`](https://github.com/vantagecompute/ansible-role-vantage_agents) installs the same agents and is the default path of the Vantage Compute `v8x` tool. The separate module `terraform-vantage-tunnel` installs the tunnel on its own; do not use it and `install_tunnel` on the same node.

## What this module does not do

It does not install Slurm or MariaDB. The node must already run Slurm with slurmrestd and a JWT signing key at `/etc/slurm/jwt_hs256.key`, as the Vantage image does. The install scripts check this first and stop with a clear message when something is missing.

It changes Slurm's configuration only with `configure_slurm_jwt` (its token settings, see [Slurm and Vantage tokens](#slurm-and-vantage-tokens)) and `install_observability` (the settings in [Monitoring](#monitoring)). Without it, or the same done another way (the Vantage image, or the `vantage-slurmctld` charm's `vantage-oidc` relation), the tunnel and the auth proxy run, but Slurm answers every Vantage request with HTTP 511.

## Requirements

- Terraform 1.4 or newer.
- A node running Ubuntu 26.04 on x86_64. Other platforms are not supported yet. With `configure_slurm_jwt`, the same for each machine in `slurm_jwt_hosts`.
- SSH access to the node as root, or as a user with passwordless `sudo`.
- `curl`, `python3` and `systemd` on the node (a stock Ubuntu 26.04 server has them).
- A Vantage cluster and its Keycloak client credentials. The client ID is the cluster ID.
- Outbound HTTPS from the node to the artifact CDN, the Keycloak realm, the Vantage API and vref-api. With `install_tunnel`, outbound access to the Vantage tunnel service (UDP for QUIC, or TCP 443). With `install_sssd`, access to the Ubuntu archive and to your LDAP server (`ldap_url`).
- With `install_observability`, `install_sssd` on other machines or `install_shared_storage`: the same SSH access and platform on each machine in `cluster_hosts`, `monitoring_host` and `nfs_server_host`, each reachable from the others at the address you give, and outbound HTTPS from the monitoring machine to GitHub (Prometheus, Loki, Vector), `apt.grafana.com` and `repos.influxdata.com`.
- A Slurm whose `slurm` user (`slurm_user`, the user slurmctld runs as) sees every user's jobs, which it does unless that variable names another user. vref-agent reads jobs as that user.

## Usage

```hcl
module "vantage_agents" {
  source = "github.com/vantagecompute/terraform-vantage-agents"

  host            = "10.0.0.5"
  ssh_user        = "ubuntu"
  ssh_private_key = file("~/.ssh/id_ed25519")

  client_id     = var.cluster_id
  client_secret = var.cluster_client_secret
  oidc_base_url = "https://auth.vantagecompute.ai"
  api_base_url  = "https://apis.vantagecompute.ai"

  ldap_url             = "ldaps://openldap.vantagecompute.ai"
  ldap_organization_id = var.organization_id
  ldap_bind_password   = var.ldap_bind_password

  vref_api_url = "https://apis.vantagecompute.ai"

  # cluster-presence-agent is not published on the 0.1 track yet, so the
  # default release_track cannot install it. Pin it (see Versions).
  presence_agent_version = "0.1.1"

  # Optional: the tunnel to Vantage, Slurm's trust in Vantage tokens, and SSSD.
  install_tunnel      = true
  vantage_url         = "https://app.vantagecompute.ai"
  configure_slurm_jwt = true
  # slurm_jwt_hosts   = ["10.0.0.2"] # where slurmctld and slurmdbd run, when not on host
  install_sssd = true
}
```

To bring the whole cluster to what the Juju bundle gives it, add its machines and the monitoring machine:

```hcl
  cluster_hosts = {
    slurmctld = ["10.0.0.2"]
    slurmdbd  = ["10.0.0.3"]
    slurmd    = ["10.0.0.10", "10.0.0.11"]
    login     = ["10.0.0.5"] # host, too, to get SSSD, the exporter and the mounts
  }
  install_observability  = true
  monitoring_host        = "10.0.0.9"
  collect_job_logs       = true # Slurm 26.11 or newer
  job_profiling          = true
  install_shared_storage = true # NFS from monitoring_host unless nfs_server_host is set
```

## Versions

Each binary is downloaded from the artifact CDN at `/binaries/<name>/linux-amd64/<version>/`. By default every binary follows `release_track` (`0.1`): the newest release on that line. A `<name>_version` variable pins one binary to an exact version, or to `latest`.

Not every binary is published under every alias. As of this release the CDN has:

| Binary | `0.1` | `latest` | Exact versions seen |
| --- | --- | --- | --- |
| slurm-accounts-reconciler | yes | yes | |
| vref-agent | yes (0.1.20) | yes (0.2.1) | 0.1.20, 0.2.1 |
| cluster-presence-agent | **no** | yes | 0.1.1 |
| vantage-auth-proxy | yes | yes | 0.1.10 |
| vantage-tunnel-client | yes | yes | 0.1.31 |

So **set `presence_agent_version`** (to `"0.1.1"`, or `"latest"`) unless you turn the presence agent off. Without it the apply stops at the presence agent with:

```
vantage-agents: the artifact CDN has no cluster-presence-agent release 0.1 (HTTP 403). Set presence_agent_version to a published release, for example "latest" or an exact version, and apply again.
```

The CDN answers 403, not 404, for a version that was never published. The same message names the variable to set for any other binary. The components before the presence agent stay installed, so the next apply only installs what is missing.

## Variables

Required:

| Name | Meaning |
| --- | --- |
| `host` | IP address or DNS name of the node. |
| `ssh_user` | SSH user. Root, or a user with passwordless `sudo`. |
| `ssh_private_key` | The contents of the SSH private key (use `file()`), not a path. |
| `client_id` | The cluster's Keycloak client ID, which is the cluster ID. |
| `client_secret` | The client secret. |
| `oidc_base_url` | Keycloak base URL without `/realms/vantage`. |
| `api_base_url` | Base URL of the Vantage API the presence agent reports to. |
| `ldap_url` | LDAP URL of your organization. |
| `ldap_organization_id` | Your organization ID. |
| `ldap_bind_password` | The LDAP bind password. |
| `vref_api_url` | Base URL of vref-api. Required while `install_vref_agent` is true. |

Optional:

| Name | Default | Meaning |
| --- | --- | --- |
| `ssh_port` | `22` | SSH port of the node. |
| `install_vref_agent` | `true` | Install vref-agent. |
| `install_presence_agent` | `true` | Install the presence agent. |
| `install_tunnel` | `false` | Install vantage-auth-proxy and vantage-tunnel-client. |
| `install_sssd` | `false` | Install and configure SSSD. |
| `configure_slurm_jwt` | `false` | Make slurmctld and slurmdbd accept Vantage user tokens. See [Slurm and Vantage tokens](#slurm-and-vantage-tokens). |
| `slurm_jwt_hosts` | `[]` | With `configure_slurm_jwt`: the machines that run slurmctld or slurmdbd, backup controllers included, reached with the same SSH user, port and key. Empty means `host`. |
| `uninstall_on_destroy` | `true` | Remove a component when it is destroyed. See [Removing](#removing). |
| `artifacts_url` | `https://vantage-artifacts.vantagecompute.ai` | Where the binaries are downloaded from. |
| `release_track` | `0.1` | The release line, `MAJOR.MINOR`, each binary follows: the newest release on it. A `0.2` release never reaches a node on `0.1`. See [Versions](#versions). |
| `reconciler_version` | `release_track` | Reconciler version. Pin it in production. |
| `vref_agent_version` | `release_track` | vref-agent version. Pin it in production. |
| `presence_agent_version` | `release_track` | Presence agent version. **Set it**: there is no `0.1` release of it yet. |
| `auth_proxy_version` | `release_track` | vantage-auth-proxy version, 0.1.9 or newer. |
| `tunnel_client_version` | `release_track` | vantage-tunnel-client version. |
| `slurmrestd_url` | `http://127.0.0.1:6820` | The cluster's slurmrestd, for the agents and the auth proxy. With vref-agent installed: `https`, or `http` on the node's loopback address. |
| `slurmrestd_tls_ca_file` | empty | Path on the node of a PEM bundle to verify an `https` slurmrestd with, for a cluster whose Slurm TLS chains to its own authority (for example `/etc/slurm-tls/ca.crt`). |
| `slurm_user` | `slurm` | The user slurmctld runs as. The reconciler and vref-agent sign their Slurm tokens for it. Not `root`. |
| `vref_container_engine` | empty | `pyxis` or `apptainer`; leave empty when the cluster runs neither. |
| `vantage_url` | empty | The Vantage web app URL, for example `https://app.vantagecompute.ai`. Required with `install_tunnel`. |
| `cluster_name` | from `client_id` | The short name the auth proxy serves Slurm under, `/slurm-api/<cluster_name>/`. Empty takes `client_id` without its trailing organization ID, as the charm does. |
| `tunnel_transport` | empty | `auto`, `quic` or `yamux`. Empty leaves the tunnel client's default. |
| `proxy_endpoints` | `{}` | Extra services the auth proxy serves. See [The tunnel](#the-tunnel). |

The output `installed_components` lists what the module installed, `proxy_url` is where Vantage reaches slurmrestd through the tunnel, and `slurm_jwt_hosts` lists the machines whose Slurm accepts Vantage tokens through the module.

## The tunnel

With `install_tunnel = true` the module installs both binaries with their own `systemd-setup`, as v8x and the charm do, and writes:

- `/etc/vantage/vantage-auth-proxy/env`: the cluster name, the Keycloak issuer, the audience (`client_id`), the listen address `127.0.0.1:8888`, the public URL `https://<client_id>.clusters.<env>` (`<env>` is `vantage_url`'s host without `app.`), and a session secret derived from the client secret.
- `/etc/vantage/vantage-auth-proxy/proxy.yaml`: the upstreams. slurmrestd comes first, at `slurmrestd_url`, served at `/slurm-api/<cluster_name>/`; with `slurmrestd_tls_ca_file` set it is verified against that bundle with post-quantum TLS (`pq`), as Slurm's `tls/s2n` needs. A drop-in starts the proxy with `-f proxy.yaml`.
- `/etc/vantage/vantage-tunnel-client/env`: the client credentials, `vantage_url`, and the forward to `localhost:8888`.

With a CA bundle, a path unit (`vantage-auth-proxy-slurm-ca.path`) restarts the proxy whenever the bundle changes, since the proxy reads it only when it starts.

Each extra service in `proxy_endpoints` is served next to slurmrestd. For Grafana, with the settings the `vantage-observability` charm publishes:

```hcl
proxy_endpoints = {
  grafana = {
    prefix          = "/grafana"
    target          = "10.0.0.7:3000"   # host:port, or an http(s) URL
    token_header    = "X-JWT-Assertion" # Grafana's auth.jwt header
    omit_cluster    = true              # served at /grafana/, not /grafana/<cluster_name>/
    browser_session = true              # a cookie session for browsers
    application     = true
    login_param     = "auth_token"
  }
}
```

The module checks at plan time what the auth proxy would refuse at start: prefixes that overlap each other or `/slurm-api`, a prefix of `/vdeployer` (or under it) or an omit-cluster `/healthz`, a target with a path, a token header of `Authorization` or `X-Slurm-*`, and a login parameter of `vjwt`. Grafana itself must accept the token: its `root_url` should be `https://<client_id>.clusters.<env>/grafana/`, and its `auth.jwt` must expect the audience `client_id`.

Run one tunnel per cluster: two nodes connected with the same client ID compete for it.

## SSSD

With `install_sssd = true` the module installs `sssd-ldap`, `libnss-sss`, `libpam-sss` and `sssd-tools` and writes:

- `/etc/sssd/sssd.conf`: your organization's directory at `ldap_url`, bound as `cn=sssd-binder,ou=ServiceAccounts,ou=<ldap_organization_id>,ou=organizations,dc=vantagecompute,dc=ai` with `ldap_bind_password`, and only users granted this cluster (`vantageClusterAccess`) may log in. Users listed twice in a group would break SSSD's cache, so `ldap_user_member_of` points at an attribute that does not exist, as in the charm.
- `/etc/nsswitch.conf`: `sss` before `systemd` for users and groups, and `shadow` from files only.
- PAM `mkhomedir`, so a user's home directory is made at their first login.
- `/etc/ssh/sshd_config.d/99-vantage-sssd.conf`: SSH public keys from LDAP (`sss_ssh_authorizedkeys`). Local `authorized_keys` files still work.

A change to the settings clears SSSD's cache, which an old cache would otherwise keep serving. SSSD logs at level 3, not the charm's 7, which fills a disk quickly.

Install it on every node users log in to, and on the slurmctld node unless Slurm is set up with `use_client_ids`: slurmctld looks up each job's user when it builds the job credential.

## Slurm and Vantage tokens

The auth proxy checks each request's Vantage token and passes it on to slurmrestd, which runs it as that user against slurmctld and slurmdbd. They must check the token themselves: it is an RS256 token signed by the Vantage realm, and a Slurm that trusts only its own HS256 key (`jwt_key=`) refuses it, so slurmrestd answers HTTP 511 (and 502 for `/slurmdb`).

With `configure_slurm_jwt = true`, on each machine in `slurm_jwt_hosts` (by default `host`), the module:

1. Finds slurmctld and slurmdbd by their systemd units, and their configuration through `SLURM_CONF` in the unit or its environment files (`slurmdbd.conf` is next to `slurm.conf`). A unit installed but not used (no configuration, neither enabled nor running) is left out.
2. Fetches the realm's keys from `<oidc_base_url>/realms/vantage/protocol/openid-connect/certs` and checks them as Slurm will: JSON, every key with a `kid`, at least one RS256 signing key. Nothing reaches Slurm that would stop it at startup.
3. Writes them to `jwks.json` next to the configuration (`0644`, owned like `slurm.conf`), before it changes any setting.
4. Adds `auth/jwt` to `AuthAltTypes`, and `jwks=<that file>,userclaimfield=preferred_username` to `AuthAltParameters`, keeping what was there (`jwt_key=`, `use_jwt_client_ids`). It edits the line Slurm uses, which may be in an `Include`d file, through symlinks, and appends one only when there is none.
5. Restarts slurmdbd, then slurmctld (both read the keys only at startup), and checks each stays up. One that does not: every file is put back, the daemons restarted as they were, and the apply fails with the daemon's last log lines.
6. Installs `vantage-slurm-jwks-refresh.timer`, which fetches the keys every hour and restarts a daemon only when they change, so a key Keycloak adds reaches Slurm without an apply.

Nothing is needed on slurmrestd, slurmd or sackd: they pass the token on and never load the keys.

A second apply changes nothing. A daemon is restarted when its key file or settings changed after it started, whoever changed them, so an apply that failed half way, or a backup controller whose `slurm.conf` another machine edited (a shared `/etc/slurm`), is caught up by the next run. What a configuration said before the module is kept next to it (`.vantage-agents-slurm-jwt.json`, root-only), so machines that share it agree on it.

It leaves alone what is not its own:

- A `jwks=` file that holds another issuer's keys (your own identity provider) stays as it is: Slurm is pointed at `vantage-jwks.json`, which holds both, and the hourly refresh keeps both in step.
- A `userclaimfield` other than `preferred_username` stops the apply: Slurm reads one claim for every issuer, so choosing is yours.
- A setting continued over lines with `\`, or an `Include` of a file that does not exist, stops it with the file and line.
- A cluster that already trusts the realm (the Vantage image, the `vantage-slurmctld` charm) keeps its files; the module takes over the refresh.

On a Juju cluster this works with the charms: the charms write `slurm.conf` only when it is missing and edit only their own keys, and the `vantage-slurmdbd` charm sets the same two values when the key file exists. Prefer the charm's `vantage-oidc` relation where you deploy the `vantage-cluster-tunnel` charm; this is for the tunnel this module installs.

Destroy takes back exactly what was added (other changes since are kept), removes the key file the module made (unless Slurm still names it), restarts the daemons and removes the timer.

## The cluster's other machines

`cluster_hosts` lists the cluster's machines by role (`slurmctld`, `slurmdbd`, `slurmd`, `login`, `slurmrestd`). The module reaches each one like `host`, with the same SSH user and key, and installs on it what its role needs. Give each by an address the others reach it at: Prometheus scrapes it, the NFS server exports to it and the compute nodes send their job logs from it. The addresses name Terraform resources, so they must be known at plan time.

`host` is not compared with them (it may come from another resource): list it in `cluster_hosts` too, under its role (`login` or `slurmrestd`, usually), for it to get SSSD, the exporter and the mounts. Without `cluster_hosts`, `install_sssd` installs SSSD on `host` alone, as before.

What goes where:

| Piece | Machines |
|---|---|
| SSSD (`install_sssd`) | every machine in `cluster_hosts` |
| Node exporter (`:9100`) | every machine, and the monitoring and NFS machines |
| Per-job exporter (`:9798`) | `slurmd` |
| Allocation exporter (`:9799`) | the first `slurmctld` |
| Slurm settings | each `slurmctld` |
| Job log collector | `slurmd`, with `collect_job_logs` |
| `/home` over NFS | `slurmctld`, `slurmd`, `login` |
| `/vref-work` over NFS | `slurmd`, `login` |

They are set up in three phases: the servers (the monitoring machine and the NFS server), then each machine's pieces, then the Slurm settings, so that Slurm points only at what is already running. The presence agent still comes last.

## Monitoring

With `install_observability = true` and a `monitoring_host`, the module sets up the monitoring machine as the `vantage-observability` charm does:

- **Prometheus** 2.53.5 on `127.0.0.1:9090`, scraping slurmctld's own metrics (`:6817/metrics/{jobs,nodes,partitions,scheduler,jobs-users-accts}`), the node, per-job and allocation exporters, every `scrape_interval`, kept `metrics_retention_days`. With `metering` (on by default), it sends the billed Slurm usage series to `https://apis.<env>/metering/v1/write` as the cluster's client, which must hold `metering:slurm-usage:upsert`.
- **Grafana** (`grafana_version`, from `apt.grafana.com`) on the machine's address, port 3000, with the module's own system boards (node exporter, cluster, node and partition overviews) in the Administrator folder. Users sign in with their Vantage token, which Grafana checks itself against the realm's keys: `grafana:admin`, `grafana:write` and `grafana:read` on the cluster's client make a user a server admin, an Editor or a Viewer, and no grant means no access. The login form is off. The built-in `admin` gets a random password, kept in `/var/lib/terraform-vantage-agents/monitoring/grafana-admin-password` (root only), for the module's own timers. The module's Grafana settings are in `/etc/grafana/vantage-agents.env`, which a drop-in adds to `grafana-server.service`; `/etc/default/grafana-server` stays the package's. A Grafana the monitoring machine already has is used as it is: the module adds no repository or pin, changes neither its version nor its admin password (it uses `admin`/`admin` if that works, or the password you put in `grafana-admin-password`), and destroy takes back its data sources; the teams and folders the team sync made stay. When the machine already has an `apt.grafana.com` source, the module uses it instead of adding its own.
- **The tunnel route**: with `install_tunnel`, the auth proxy serves Grafana at `/grafana`, as the charm publishes it.
- **The Grafana team sync** (`grafana_teams_sync`, on by default): every minute, each of the cluster's Vantage teams becomes a Grafana team with its members and a folder, the cluster's Slurm dashboards are published in its owner team's folder, and the Administrator folder is kept to admins. See [The cluster's dashboards](#the-clusters-dashboards).

### The cluster's dashboards

The team sync lays Grafana out as vdeployer does, so the Vantage console finds a cluster's boards the same way on either kind of cluster:

```
Administrator                     uid vantage-administrator       the Admin role only
<team>                            uid <team id>                   the team: Edit; no Viewer or Editor role
  slurm                           uid <team8>-slurm               (owner team only, inherits)
    <cluster>                     uid <team8>-slurm-<cluster>
      <cluster> - Cluster Overview          slurm-<cluster>-cluster-overview
      <cluster> - Partitions Deep Dive      slurm-<cluster>-partitions
      <cluster> - Node Health & Resources   slurm-<cluster>-nodes
      <cluster> - Job Analytics             slurm-<cluster>-jobs
      <cluster> - Jobs User Activity        slurm-<cluster>-jobs-user-activity
      <cluster> - Scheduler & Backfill      slurm-<cluster>-scheduler
      <cluster> - Users & Accounts          slurm-<cluster>-users-accounts
      <cluster> - Job Profiling             slurm-<cluster>-job-profiling   (job_profiling)
      <cluster> - Cluster Logging           slurm-<cluster>-cluster-logging (collect_job_logs)
      <cluster> - Logs Overview             slurm-<cluster>-logs-overview   (collect_job_logs)
      <cluster> - Logs by Component         slurm-<cluster>-logs-components (collect_job_logs)
      <cluster> - Job Logs                  slurm-<cluster>-job-logs        (collect_job_logs)
```

`<team8>` is the first 8 characters of the team id, and `<cluster>` is the client id without its organization id. Grafana takes uids of at most 40 characters, so with a cluster name longer than 15 characters `jobs-user-activity` is skipped (`dashboards_skipped` in `last-result.json`); the console looks for that exact uid, so a shortened one would open nothing. Register clusters with a lowercase name: the console builds the uids from the name as registered, and the client id (so `<cluster>` here) is lowercase. Every team gets its folder; only the owner team's holds `slurm/<cluster>`, so only its members and Grafana admins open the cluster's boards. Nothing else is made under a team: vdeployer's `develop/` and `kubernetes/` folders belong to a Kubernetes cluster. Nothing sits at the root (General).

- **Owner team**: `grafana_owner_team` (v8x passes `--team`), matched ignoring case; else a team named after the client id; else the cluster's only team. With none of these (several teams and no `grafana_owner_team`), the boards go in the Administrator folder, as vdeployer files a cluster it knows no owner for, and `/var/lib/vantage-grafana-teams/last-result.json` says why. A `grafana_owner_team` that is not one of the cluster's teams (renamed, mistyped) moves nothing: the boards stay where they are, as vdeployer keeps a board whose owner it cannot resolve, until the name is fixed.
- **Pruning**: a board the sync no longer publishes is deleted (job profiling without InfluxDB, the log boards without Loki). When the owner changes, the boards move, and the old owner's `slurm/<cluster>` and `slurm` folders are deleted once empty. A folder holding a board or library panel someone made there is kept, and so is one Grafana refuses to delete (it holds alert rules).
- **The boards** are every board vdeployer files under a Slurm cluster, the set the console links to: `tools/export_slurm_dashboards.py` regenerates `files/grafana_teams/dashboards/` from a vdeployer checkout (`SOURCE` names the commit), changing only the InfluxDB uid, the Loki scope (service `slurm-jobs` where vdeployer has a Kubernetes namespace), and how the job profiling panels draw sparse samples: Slurm writes one every 10 to 30 s, so the panels join gaps under 2 minutes and draw a sample that stays alone as a point, else a range of a few minutes shows no line at all. Panel ids and variables are vdeployer's. Job Logs is this module's own: every job's output with the Slurm field filters (see [Filtering job logs](#filtering-job-logs)); vdeployer's Job Logs board is its adaptation of this one, with the same uid. Loki here holds job output only (`slurm_component` `job` and `job_event`), not the daemons' logs, so the per-daemon parts of Cluster Logging, Logs Overview and Logs by Component (controller, accounting, restapi, compute, login) stay empty.
- **Without the team sync** there is no owner team: the Job Logs board is provisioned into the Administrator folder, so only Grafana admins open it, and the other Slurm boards are not published. Turning the sync off leaves what it published where it was.

#### A job's output, for the console

The Cluster Logging board's **Job Output** panel (id 27, as on vdeployer) shows one job's output, newest first. The console embeds it as a solo panel through the cluster's tunnel, which signs the user in:

```
https://<client id>.clusters.<env>/grafana/d-solo/slurm-<cluster>-cluster-logging?orgId=1&panelId=27&var-log_job=<job id>&from=<start ms>&to=<end ms>
```

Set `from` a little before the job started and `to` after it ended (or `now`, with `&refresh=10s` for a running job). The user sees the output only if the job is theirs, through the Loki gate, and the board only if they are in the owner team; Grafana admins see every job. `var-log_search=<text>` narrows the lines.

On each `slurmctld` machine it sets `MetricsType=metrics/openmetrics` in `slurm.conf`, restarts slurmctld and runs `scontrol reconfigure`. Like the token settings, a key the site already set to something else stops the apply instead of being taken over, and destroy puts back what was there.

With `job_profiling`, the monitoring machine also runs **InfluxDB** 1.12 (port 8086, authentication on), with a `vantage_profiling` database kept `job_profiling_retention_days`, a write-only user for Slurm and a read-only one for Grafana. The module sets `AcctGatherProfileType=acct_gather_profile/influxdb` in `slurm.conf` and the `ProfileInfluxDB*` keys in `acct_gather.conf` (`0600`, owned by `SlurmUser`), which slurmctld hands to configless nodes. The Job Profiling dashboard shows it.

The passwords that two machines must share (Slurm's for InfluxDB, the job log receiver's) are derived from `client_secret`, so they change when it is rotated and the next apply sets them everywhere. InfluxDB's own admin, like Grafana's, has a random password kept on the monitoring machine.

## Job logs

With `collect_job_logs = true` (Slurm 26.11 or newer), every job's output goes to Loki on the monitoring machine:

1. Slurm's relay plugin (`RelayIOPlugin=relay_io/uds_json`, `RelayIODefaultEnabled=yes`) sends each line of a job's output and each job and step start and end, as JSON, to a socket on its compute node (`/run/vantage-relay-io/relay-io.sock`). The job's output files are written as before.
2. A collector on each `slurmd` machine (Vector, as root with no capabilities, as Slurm requires of the socket's owner) forwards them to a receiver on the monitoring machine (port 9880, basic auth), buffering on disk while it is away.
3. The receiver writes them to Loki (`127.0.0.1:3100`, kept `job_log_retention_days`), in a tenant named after the job's Slurm user (`slurm-<user>`). Stream labels: `service_name` (`slurm-jobs`), `cluster`, `node`, `slurm_component` (`job` for output, `job_event` for starts and ends), `slurm_stream` and `slurm_user`. Structured metadata: `slurm_job_id`, `slurm_sluid`, `slurm_step`, `slurm_task`, `slurm_partition` and `slurm_account`. Slurm names the partition and account on job events only; the receiver copies them onto the job's output lines.

Each user reads the output of their own jobs, and Grafana admins (`grafana:admin`) read every job's. The Loki data source is in Grafana's main organization, and the **Cluster Logging** and **Job Logs** boards are with the cluster's other boards (see [The cluster's dashboards](#the-clusters-dashboards)), so only the owner team's members and Grafana admins open them. Outside the owner team, a Grafana Editor (`grafana:write`) can still query their own jobs in **Explore**, which Viewers do not get.

Grafana cannot keep a data source from some members of an organization, so the check is made between Grafana and Loki, by a gate on the monitoring machine (`vantage-loki-gate.service`, `127.0.0.1:3101`, `files/loki_gate.py`):

- On every query, Grafana sends a short-lived token it signs itself, naming the signed-in user and their role. The gate checks it against Grafana's own keys (`/api/signing-keys/keys`).
- An organization Admin reads every tenant. Anyone else reads only `slurm-<their Grafana login>`, and the login is their Slurm user: both come from the Vantage token's `preferred_username`.
- The gate passes on only Loki's read API. Anything else is refused: a request without a valid token, pushes, deletes, rules and live tail.
- A record without a user (or with a name Loki cannot take) goes to the `slurm-_unattributed` tenant, which only admins read. The receiver lists the tenants in `/var/lib/vantage-log-tenants`, names only, for the gate.

### Filtering job logs

The stream labels are in the query builder's **Label filters** list. The structured metadata fields are not: Grafana fills that list from Loki's label index, which holds stream labels only. Filter on them after the selector instead, with any of:

- In the builder, **Operations > Label filters > Label filter expression**, for example `slurm_job_id` `=` `4242`.
- In code mode, `{service_name="slurm-jobs"} | slurm_job_id="4242" | slurm_partition="gpu"`. After the `|`, Grafana suggests the field names it finds in recent lines.
- In a log line's details, the filter buttons next to a field.
- On a dashboard, a Query variable on the `loki` data source with query type **Detected field values**, a field such as `slurm_job_id`, and a stream selector such as `{service_name="slurm-jobs"}`; then `| slurm_job_id=~"$job"` in the panels. The values come from recent lines, so a rare value may be missing from the list; give "All" the custom value `.*`, which also passes lines without the field. Stream labels use **Label values** instead. The Job Logs board (`slurm-<cluster>-job-logs`) does both.

The per-job fields stay structured metadata on purpose: as labels, every job would make new Loki streams, and a large array job would hit Loki's limit of 5000 active streams per tenant, after which Loki drops lines. `slurm_user` costs nothing as a label, as each tenant holds one user. A field filter reads every line of the streams the selector picks, so narrow the selector (`slurm_component`, `node`, `slurm_user`) and the time range first.

The receiver keeps a job's partition and account in memory from its `job_start`. After the receiver restarts, the output of jobs already running carries neither until they are requeued. A record whose user cannot be a tenant name keeps the name as `slurm_user_unmapped`, in `slurm-_unattributed`.

An earlier release provisioned a **Slurm job logs** board in General (`vantage-slurm-job-logs`). The next apply removes its provider and directory, Grafana the board, and the team sync deletes it if Grafana kept it. An earlier one still kept job logs in a Grafana organization of their own, **Slurm job logs**. The next apply removes that organization, its timer and `/etc/grafana/vantage-agents-orgs.env`. Logs written before tenants were switched on stay in Loki's default tenant (`fake`), which admins keep reading until they expire.

Things to know:

- Live tail in Explore is not available: Grafana's live connections are off, as the auth proxy cannot carry WebSockets, and the gate refuses tail.
- Grafana alert rules cannot query job logs: alerts run without a user, so the gate has no token to check.
- A user with no jobs yet reads an empty tenant: no error, no logs.
- While Slurm relays a job's output it writes the output files as root, so disk quotas and `ulimit -f` do not apply to them.
- Slurm drops records when the collector cannot keep up; the module raises the node's datagram queue to 512.
- `SerializerPlugins` must include `serializer/json`, or leave it unset. The apply checks both this and the Slurm version.
- On a cluster run by the Vantage Slurm charms, slurmctld's charm re-reads slurm.conf, and a charm that does not know the `RelayIO*` keys blocks with "failed to render TLS into slurm.conf" (Slurm itself keeps running). Refresh `vantage-slurmctld` to a revision that knows them before turning job logs on, or set `collect_job_logs = false`.

## Shared storage

With `install_shared_storage = true`, `nfs_server_host` (by default `monitoring_host`) exports `<nfs_export_root>/home` and `<nfs_export_root>/vref-work` to the cluster's machines, and they mount them as the bundle does: `/home` (with `no_root_squash`, so a user's home can be made at first login) on `slurmctld`, `slurmd` and `login`, and `vref_work_root` on `slurmd` and `login`. vref runs each submission in `<vref_work_root>/<client_id>/<submission>`; the module makes the cluster's directory `1777`.

A `/home` over NFS hides the machine's own: `ssh_user`'s `authorized_keys`, which the module itself logs in with, would be gone. So before it mounts `/home`, the module copies each local user's keys to `/etc/ssh/authorized_keys/<user>` and has sshd read them from there too. A machine that already mounts something at `/home` or `vref_work_root` stops the apply.

Destroy unmounts, removes the mount lines and the key copies, and stops exporting. The data stays on the NFS server.

## How it works

Each component is one `terraform_data` resource. It uploads a private staging directory to the node (settings, a template or two, and an install script), runs the script as root, and the script deletes the directory when it ends, so the secrets in it do not stay behind. The script gets a Keycloak token with the cluster's credentials, downloads the binary and its `.sha256` file from the artifact CDN, checks the checksum, and, when `/usr/bin` holds a different build, runs the binary's own `systemd-setup` command, which creates the service user, directories and unit. It then writes the root-only (`0600`) settings file and starts the service.

The resources run in order: reconciler and vref-agent, the servers (monitoring, NFS), each machine's pieces (SSSD among them), the tunnel, Slurm's settings, presence agent. The pieces on the cluster's other machines go up as one file each (`templates/pack.sh.tftpl`: the component's files and its script), run the same way. A resource runs again only when its inputs change: a version, a setting, or the module's own scripts. A second `terraform apply` changes nothing. The scripts are idempotent too, so `terraform apply -replace=...` is safe.

The module records what it installed, one line per binary (name, requested version, sha256), in `/etc/vantage/artifacts.lock`, the same file and format `v8x` and the Ansible roles write. It keeps its own notes for removal under `/var/lib/terraform-vantage-agents`.

The checksum comes from the same CDN as the binary, so it catches a damaged download, not a compromised CDN.

vref-agent reads Slurm the way the reconciler does: the module gives it its own copy of the Slurm JWT signing key (`/etc/vantage/vref-agent/jwt_hs256.key`, `0640 root:vref-agent`), and it signs its own short-lived tokens for `slurm_user`, so nothing mints or refreshes a token for it. Slurm wants its key readable by its own user alone, so each agent signs with a copy, and a path unit (`vantage-agents-jwt-key-sync.path`) re-copies the key to both agents whenever Slurm's changes, and once at every boot for a key replaced while the node was down: after a key rotation their tokens are accepted again within minutes, with nothing to apply. It refreshes the copies the module made and never creates one, so an agent that was not set up to sign is never handed the key. A node installed by an earlier release of this module has its `vref-agent-slurm-token` timer, script and token file removed; the `vrefagent` user is left in place. The slurmctld wake-up hook is not wired: that means editing `slurm.conf`, which belongs to whoever owns your Slurm configuration.

## Removing

Each component also has an uninstall resource, which does nothing until it is destroyed. Then it uploads `scripts/uninstall.sh` and runs it as root for that component. That happens on `terraform destroy`, and when you turn a component's `install_*` off. It does not happen on an upgrade or a `-replace`: those replace the install resource only.

A destroy removes, in this order:

1. The presence agent, so the cluster shows as disconnected first.
2. Slurm's token settings (`configure_slurm_jwt`), on each machine: see [Slurm and Vantage tokens](#slurm-and-vantage-tokens). With `install_observability`, the monitoring settings in `slurm.conf` and `acct_gather.conf` too, so Slurm stops sending to what goes next.
3. The tunnel: the tunnel client, then the auth proxy, its drop-in and the CA watch.
4. Each machine's pieces: the job log collectors, the exporters, the NFS mounts (unmounted, the key copies removed once sshd reads keys from home again; a mount still in use is detached and lets go when its last user does), and SSSD. SSSD's removal, on each machine: the SSH drop-in goes (sshd is reloaded), `mkhomedir` is turned off if the module turned it on, `sssd.conf` goes (or the node's own is put back), the packages the module installed and the dependencies only they needed are purged, a `sssd` the node had before is left enabled or disabled as it was, and `nsswitch.conf` is put back as the module found it.
5. The servers: the monitoring machine (Prometheus, Grafana, Loki, the receiver and InfluxDB, with their data, users and packages, when the module installed them) and the NFS server's exports (the data stays).
6. vref-agent, and then the reconciler: their units, binaries, users and groups, settings, state, logs, key copies, lock lines and the reconciler's drop-in. vref-agent's slurmctld hook in `/usr/libexec/vref-agent` stays while the Slurm configuration names it.
7. The shared pieces: the key sync unit once no agent holds a key copy, the download cache, and `/etc/vantage/artifacts.lock` and `/etc/vantage` only when nothing else is left in them.

A binary the node already had from the Vantage image (the module notes this before its first install: the image ships unit files for it, or `/opt/vantage`) keeps its binary, user, units and data. The module's settings go, the settings files it replaced (the image's or v8x's) come back from the copies it kept, and the image's units are enabled or disabled as they were before the module.

The system users that packages' own scripts created during an install (`grafana`, `influxdb`, `prometheus`, `statd`, `_rpc`, and so on: Debian never removes them) go with the packages, unless another component of the module still uses them; the last one removed takes them.

When a step fails (the dpkg lock is held for more than ten minutes, a user cannot be removed, and so on), the uninstall goes on with the others, then fails. Terraform keeps that uninstall resource and the module keeps its notes, so the next `terraform destroy` tries again.

Installs and uninstalls on one node take turns (`flock /run/terraform-vantage-agents.lock`), so an apply that turns one component off while it changes another does not run both on the node at once.

Things to know:

- **Apply this release before you destroy.** The uninstall resources are created by an apply. A state written by an earlier release has none, and a destroy then forgets the agents without removing them.
- **Removing the module block skips the uninstall.** Terraform runs no destroy-time step for a resource that is no longer in the configuration. Run `terraform destroy -target=module.<name>` (or a full `terraform destroy`) first. Turning every `install_*` off is not enough: the reconciler and the shared pieces have no switch.
- **`uninstall_on_destroy = false` leaves the node as it is.** Set it and apply, then destroy: the uninstall resources still connect to the node, but only to drop the module's notes about it, so a later install starts from the node as it is then.
- **The node must be reachable.** A destroy fails when it cannot SSH to the node, with `uninstall_on_destroy` either way. For a node that no longer exists, use `terraform state rm`. The same goes for a machine you take out of `slurm_jwt_hosts`. A changed `host` is not an uninstall: the module configures Slurm on the new one and leaves the old one alone.
- **`slurm_jwt_hosts` takes names known at plan time.** Use addresses or variables, not attributes of resources created in the same apply. `host` may be one.
- **The SSH key is kept in state.** The uninstall resources keep the connection, the private key included, so they can reach the node later.
- **Destroy uses the values of the last apply**, but the newest `scripts/uninstall.sh`.

## Things to know

- **The release track is not tracked.** Terraform cannot see that the CDN's `0.1` (or `latest`) moved, so it does not reinstall. Pin versions, and to pick up a new release on the track run `terraform apply -replace='module.vantage_agents.terraform_data.reconciler'` (and the same for the others). This does not uninstall anything.
- **Protect your state.** Terraform stores the client secret, the LDAP password and the SSH private key in its state file, even though the variables are `sensitive`. Use an encrypted remote backend or restrict access to the state.
- **vref-agent needs a release that signs its own Slurm tokens.** Before it changes anything, and whether or not the binary is being replaced, the install script asks the build whether it reads `VREF_AGENT_SLURM_TOKEN_KEY_FILE`. When it does not, the apply fails with a clear message and the node keeps its settings, token and token timer: an older build only reads a token something else minted, and the module no longer mints one. Set `install_vref_agent = false` to leave it out.
- **Two services hold the signing key.** A copy of the JWT key lets its holder sign a Slurm token for any user. Treat the `slurm-accounts-reconciler` and `vref-agent` groups as you treat access to the key itself.
- **The LDAP base DN is fixed** to `dc=vantagecompute,dc=ai`, so the reconciler and SSSD work against the Vantage-hosted directory only.
- **Image helper.** When the node has `/opt/vantage/bin/slurm-accounts-reconciler-identity` (the Vantage image does), the reconciler runs it before it starts, so the Slurm user is an accounting operator.

## Upgrading from 1.x

This is a breaking change. The `vantage-agent` and `jobbergate-agent` installs and the `install_type` variable are gone. `cluster_name` is back with another meaning (the tunnel's cluster name). `oidc_client_id` and `oidc_client_secret` are now `client_id` and `client_secret`, and the module needs more inputs (see Variables). The module does not remove the old agents; stop and remove them on the node yourself before you apply.

## Testing

`just lint` runs `terraform fmt`, `terraform validate`, `shellcheck` and the checks of the Slurm settings helpers (`tests/test_slurm_jwt.py`: shared directories, another issuer's keys, a failure half way, symlinks, includes; `tests/test_slurm_settings.py`: a site's own choice refused, a feature turned off, destroy back to the bytes).

`just prove-observability <user> <node> <monitor> <port> <key>` applies the cluster pieces to two throwaway Ubuntu 26.04 VMs: a Slurm machine (Ubuntu's Slurm) and a monitoring machine. It checks Prometheus scrapes slurmctld and the exporters, Grafana serves the dashboards, InfluxDB and Loki through the gate, relay records sent to the node's socket reach Loki in their user's tenant, the gate refuses a request without a token, a forged token, push and tail, Vantage tokens signed with the stub realm's keys sign in an admin, a viewer and an editor to the main organization and let each read only their own jobs (the admin all of them), an earlier release's logs organization goes on the next apply, the NFS mounts work and SSH still logs in, that collect_job_logs is refused on a Slurm without relay_io, then turns job logs off, checks a second plan is empty, destroys and checks both machines are clean.

`just prove-slurm-jwt <user> <host> <port> <key>` proves `configure_slurm_jwt` on a real Slurm: it installs slurmctld, slurmdbd and slurmrestd from the Ubuntu archive on a throwaway Ubuntu 26.04 VM, signs a Keycloak-shaped token with a stand-in realm key, and checks it four ways (slurmctld, slurmdbd, and slurmrestd's `/slurm` and `/slurmdb` as the auth proxy calls them): refused before the apply (511 and 502), taken after it, a forged one never taken, a key the realm adds taken after the hourly refresh, and after destroy refused again with Slurm's files as they were, byte for byte.
 `just test <user> <host> <port> <key>` prepares a throwaway Ubuntu 26.04 VM with a stub token endpoint and artifact server, applies the module to it with every component on, checks that a second plan is empty and checks the result on the node, then destroys it and checks the node is back as it was. The VM needs the Ubuntu archive for SSSD. It proves the module's logic only. It does not prove the real binaries, the real `systemd-setup`, or that a cluster shows up in Vantage; for that, apply the module to a host from the Vantage image with a real cluster.

## License

Apache 2.0. See `LICENSE`.

## Copyright

Copyright 2025 Vantage Compute Corporation.

## Contact

For questions, support, or to report issues, please contact:

- GitHub Issues: https://github.com/vantagecompute/terraform-vantage-agents/issues
- Email: support@vantagecompute.com

### LDAP Grafana reconciler on the monitoring host

With `install_observability = true` and `grafana_teams_sync = true`, set
`grafana_reconciler_mode = "plan"` to stage the Go reconciler. The default
`off` keeps the existing Python writer. The monitoring machine needs HTTPS
access to the artifact CDN and Keycloak, and LDAPS access to `ldap_url`.
The installer uses the cluster client, the organization's SSSD binder and
Grafana's local service account. The artifact pin is
`grafana_reconciler_version = "0.1.1"`.

Specify `grafana_owner_team` if ownership is ambiguous. The Go catalog needs
a team UUID, so it stops export instead of using the Administrator fallback.
After applying plan mode, review the proposed changes on the monitoring host.

```sh
sudo sh -c 'cd /var/lib/vantage-grafana-teams && /usr/bin/vantage-grafana-reconciler plan --config /etc/vantage/grafana-reconciler/config.yaml'
```

Use one writer per Grafana organization. Check all deletions. Managed boards
absent from the inventory can be deleted even with team pruning disabled.
Set `grafana_reconciler_mode = "apply"` and reapply Terraform to hand over.
The Python timer still updates metering rules, rotates the service token,
exports the team-owned catalog and starts the Go service after validation,
including after boot. InfluxDB adds Job Profiling and Loki adds Cluster
Logging and Job Logs. Inspect both services with
`journalctl -u vantage-grafana-teams -u vantage-grafana-reconciler`.

Leave `grafana_reconciler_prune = false` until the LDAP binder sees the full
root, children, team references and memberships. Returning to `plan` or
`off` stops Go before resuming Python's original pruning policy. Rollback
does not recover deleted dashboards. Destroy removes the installed files
when uninstall on destroy is enabled.
