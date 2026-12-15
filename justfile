# Recipes for terraform-vantage-agents. Run `just` to list them.

default:
    @just --list

# Format check, validate and shellcheck.
lint:
    terraform fmt -check -recursive
    terraform init -backend=false -input=false >/dev/null
    terraform validate
    shellcheck scripts/*.sh tests/*.sh
    python3 -I tests/test_slurm_jwt.py
    python3 -I tests/test_slurm_settings.py
    python3 -I tests/test_loki_gate.py
    python3 -I tests/test_grafana_teams.py
    python3 -I tests/test_standalone.py

# Apply the module twice against a throwaway Ubuntu 26.04 VM and check that the
# second apply changes nothing, then destroy it and check the node is clean.
# The VM must be disposable and reach the Ubuntu archive (SSSD comes from apt):
# the test installs stub services and a stub artifact server. It proves the
# module's logic only; real verification needs a VM from the Vantage image and
# a real cluster.
# Usage: just test <user> <host> <port> <private-key-file>
test user host port key:
    scp -P {{port}} -i {{key}} -o StrictHostKeyChecking=accept-new tests/stub_cdn.py tests/prepare.sh {{user}}@{{host}}:
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prepare.sh'
    cd tests && terraform init -input=false >/dev/null
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform plan -detailed-exitcode -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify.sh
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_tunnel.sh
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_sssd.sh
    # A key rotated while nothing is watching is picked up at the next boot.
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/miss_rotation.sh
    tests/reboot_vm.sh {{user}} {{host}} {{port}} {{key}}
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_boot_sync.sh
    # An https slurmrestd with a private authority: both agents are told where
    # the bundle is, and each can read it as its service user.
    cd tests && TF_VAR_slurmrestd_url=https://127.0.0.1:6820 TF_VAR_slurmrestd_tls_ca_file=/etc/slurm/tls-ca.crt TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_tls_ca.sh
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false
    # An upgrade that keeps a vref-agent build which only reads a minted token
    # must be refused, by the module's own check and for that reason, and leave
    # the node as it was. Any other failure is a failure of this test.
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/stage_old_build.sh
    cd tests && ! TF_VAR_vref_agent_version=0.1.4-tokenfile TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false -no-color > old-build.log 2>&1
    grep -q 'vantage-agents: the vref-agent build 0.1.4-tokenfile .* does not read VREF_AGENT_SLURM_TOKEN_KEY_FILE' tests/old-build.log
    grep -q 'vref-agent was left as it was' tests/old-build.log
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_old_build.sh
    # terraform destroy removes everything the module installed, the refused
    # (tainted) vref-agent included, and puts back what SSSD changed.
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform destroy -auto-approve -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify_uninstall.sh

# Prove on a real Slurm that one terraform apply makes it take Vantage user
# tokens (configure_slurm_jwt), and that destroy puts it back. The VM must be a
# disposable Ubuntu 26.04 that reaches the Ubuntu archive: the recipe installs
# slurmctld, slurmdbd and slurmrestd (MariaDB, munge) from it, plus the stub
# CDN, which also serves the realm keys. Before the apply a token signed with
# the realm key is refused (slurmrestd answers 511 and 502, as through the
# tunnel); after it, it is taken; a forged one never is; a key the realm adds
# reaches both daemons through the hourly refresh; destroy restores Slurm's
# files byte for byte.
# Usage: just prove-slurm-jwt <user> <host> <port> <private-key-file>
prove-slurm-jwt user host port key:
    scp -P {{port}} -i {{key}} -o StrictHostKeyChecking=accept-new tests/stub_cdn.py tests/prepare_slurm.sh tests/proof_keys.py tests/prove_slurm_jwt.sh {{user}}@{{host}}:
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prepare_slurm.sh'
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prove_slurm_jwt.sh keys realm-k1 && sudo bash prove_slurm_jwt.sh reject realm-k1'
    cd tests/slurm_jwt && terraform init -input=false >/dev/null
    cd tests/slurm_jwt && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false
    cd tests/slurm_jwt && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform plan -detailed-exitcode -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prove_slurm_jwt.sh accept realm-k1 && sudo bash prove_slurm_jwt.sh forged realm-k1'
    # Keycloak adds a key and signs with it: the refresh (run now rather than
    # waiting for the hour) brings it to slurmctld and slurmdbd alike.
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prove_slurm_jwt.sh keys realm-k1 realm-k2 && sudo systemctl start vantage-slurm-jwks-refresh.service && sudo bash prove_slurm_jwt.sh accept realm-k2'
    cd tests/slurm_jwt && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform destroy -auto-approve -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prove_slurm_jwt.sh reject realm-k2 && sudo bash prove_slurm_jwt.sh restored'

# The cluster pieces (monitoring, job logs, profiling, shared storage) on two
# throwaway Ubuntu 26.04 VMs: a Slurm machine (Ubuntu's Slurm) and a monitoring
# machine, applied, checked, turned partly off, planned again and destroyed.
# Usage: just prove-observability <user> <node> <monitor> <port> <private-key-file>
prove-observability user node monitor port key:
    tests/prove_observability.sh {{user}} {{node}} {{monitor}} {{port}} {{key}}
