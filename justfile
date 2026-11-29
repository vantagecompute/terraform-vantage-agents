# Recipes for terraform-vantage-agents. Run `just` to list them.

default:
    @just --list

# Format check, validate and shellcheck.
lint:
    terraform fmt -check -recursive
    terraform init -backend=false -input=false >/dev/null
    terraform validate
    shellcheck scripts/*.sh tests/*.sh

# Apply the module twice against a throwaway Ubuntu 26.04 VM and check that the
# second apply changes nothing. The VM must be disposable: the test installs
# stub services and a stub artifact server. It proves the module's logic only;
# real verification needs a VM from the Vantage image and a real cluster.
# Usage: just test <user> <host> <port> <private-key-file>
test user host port key:
    scp -P {{port}} -i {{key}} -o StrictHostKeyChecking=accept-new tests/stub_cdn.py tests/prepare.sh {{user}}@{{host}}:
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash prepare.sh'
    cd tests && terraform init -input=false >/dev/null
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform apply -auto-approve -input=false
    cd tests && TF_VAR_host={{host}} TF_VAR_ssh_port={{port}} TF_VAR_ssh_user={{user}} TF_VAR_ssh_private_key="$(cat {{key}})" terraform plan -detailed-exitcode -input=false
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/verify.sh
    # A key rotated while nothing is watching is picked up at the next boot.
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo bash -s' < tests/miss_rotation.sh
    ssh -p {{port}} -i {{key}} {{user}}@{{host}} 'sudo systemctl reboot' || true
    sleep 20
    for i in $(seq 1 30); do ssh -p {{port}} -i {{key}} -o ConnectTimeout=5 {{user}}@{{host}} true 2>/dev/null && break; sleep 5; done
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
