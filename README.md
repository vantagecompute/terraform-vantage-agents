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

`terraform destroy` removes what the module installed and puts back what it changed. See [Removing](#removing).

This module replaces the old `vantage-agent` and `jobbergate-agent` install (snap or PyPI), which is retired. See [Upgrading from 1.x](#upgrading-from-1x).

Terraform is the optional way to provision these components. The Ansible role [`vantage_agents`](https://github.com/vantagecompute/ansible-role-vantage_agents) installs the same agents and is the default path of the Vantage Compute `v8x` tool. The separate module `terraform-vantage-tunnel` installs the tunnel on its own; do not use it and `install_tunnel` on the same node.

## What this module does not do

It does not install Slurm, MariaDB or InfluxDB. The node must already run Slurm with slurmrestd and a JWT signing key at `/etc/slurm/jwt_hs256.key`, as the Vantage image does. The install scripts check this first and stop with a clear message when something is missing.

It changes Slurm's configuration only with `configure_slurm_jwt`, and then only its token settings (see [Slurm and Vantage tokens](#slurm-and-vantage-tokens)). Without it, or the same done another way (the Vantage image, or the `vantage-slurmctld` charm's `vantage-oidc` relation), the tunnel and the auth proxy run, but Slurm answers every Vantage request with HTTP 511.

## Requirements

- Terraform 1.4 or newer.
- A node running Ubuntu 26.04 on x86_64. Other platforms are not supported yet. With `configure_slurm_jwt`, the same for each machine in `slurm_jwt_hosts`.
- SSH access to the node as root, or as a user with passwordless `sudo`.
- `curl`, `python3` and `systemd` on the node (a stock Ubuntu 26.04 server has them).
- A Vantage cluster and its Keycloak client credentials. The client ID is the cluster ID.
- Outbound HTTPS from the node to the artifact CDN, the Keycloak realm, the Vantage API and vref-api. With `install_tunnel`, outbound access to the Vantage tunnel service (UDP for QUIC, or TCP 443). With `install_sssd`, access to the Ubuntu archive and to your LDAP server (`ldap_url`).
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

## How it works

Each component is one `terraform_data` resource. It uploads a private staging directory to the node (settings, a template or two, and an install script), runs the script as root, and the script deletes the directory when it ends, so the secrets in it do not stay behind. The script gets a Keycloak token with the cluster's credentials, downloads the binary and its `.sha256` file from the artifact CDN, checks the checksum, and, when `/usr/bin` holds a different build, runs the binary's own `systemd-setup` command, which creates the service user, directories and unit. It then writes the root-only (`0600`) settings file and starts the service.

The resources run in order: reconciler, vref-agent, SSSD, tunnel, Slurm's token settings, presence agent. A resource runs again only when its inputs change: a version, a setting, or the module's own scripts. A second `terraform apply` changes nothing. The scripts are idempotent too, so `terraform apply -replace=...` is safe.

The module records what it installed, one line per binary (name, requested version, sha256), in `/etc/vantage/artifacts.lock`, the same file and format `v8x` and the Ansible roles write. It keeps its own notes for removal under `/var/lib/terraform-vantage-agents`.

The checksum comes from the same CDN as the binary, so it catches a damaged download, not a compromised CDN.

vref-agent reads Slurm the way the reconciler does: the module gives it its own copy of the Slurm JWT signing key (`/etc/vantage/vref-agent/jwt_hs256.key`, `0640 root:vref-agent`), and it signs its own short-lived tokens for `slurm_user`, so nothing mints or refreshes a token for it. Slurm wants its key readable by its own user alone, so each agent signs with a copy, and a path unit (`vantage-agents-jwt-key-sync.path`) re-copies the key to both agents whenever Slurm's changes, and once at every boot for a key replaced while the node was down: after a key rotation their tokens are accepted again within minutes, with nothing to apply. It refreshes the copies the module made and never creates one, so an agent that was not set up to sign is never handed the key. A node installed by an earlier release of this module has its `vref-agent-slurm-token` timer, script and token file removed; the `vrefagent` user is left in place. The slurmctld wake-up hook is not wired: that means editing `slurm.conf`, which belongs to whoever owns your Slurm configuration.

## Removing

Each component also has an uninstall resource, which does nothing until it is destroyed. Then it uploads `scripts/uninstall.sh` and runs it as root for that component. That happens on `terraform destroy`, and when you turn a component's `install_*` off. It does not happen on an upgrade or a `-replace`: those replace the install resource only.

A destroy removes, in this order:

1. The presence agent, so the cluster shows as disconnected first.
2. Slurm's token settings (`configure_slurm_jwt`), on each machine: see [Slurm and Vantage tokens](#slurm-and-vantage-tokens).
3. The tunnel: the tunnel client, then the auth proxy, its drop-in and the CA watch.
4. SSSD: the SSH drop-in goes (sshd is reloaded), `mkhomedir` is turned off if the module turned it on, `sssd.conf` goes (or the node's own is put back), the packages the module installed and the dependencies only they needed are purged, a `sssd` the node had before is left enabled or disabled as it was, and `nsswitch.conf` is put back as the module found it.
5. vref-agent, and then the reconciler: their units, binaries, users and groups, settings, state, logs, key copies, lock lines and the reconciler's drop-in. vref-agent's slurmctld hook in `/usr/libexec/vref-agent` stays while the Slurm configuration names it.
6. The shared pieces: the key sync unit once no agent holds a key copy, the download cache, and `/etc/vantage/artifacts.lock` and `/etc/vantage` only when nothing else is left in them.

A binary the node already had from the Vantage image (the module notes this before its first install: the image ships unit files for it, or `/opt/vantage`) keeps its binary, user, units and data. The module's settings go, the settings files it replaced (the image's or v8x's) come back from the copies it kept, and the image's units are enabled or disabled as they were before the module.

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

`just lint` runs `terraform fmt`, `terraform validate`, `shellcheck` and the checks of the Slurm settings helper (`tests/test_slurm_jwt.py`: shared directories, another issuer's keys, a failure half way, symlinks, includes).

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
