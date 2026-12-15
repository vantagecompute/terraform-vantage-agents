#!/bin/bash
# The monitoring machine, as the vantage-observability charm sets it up, plus
# job logs: Prometheus (127.0.0.1:9090), Grafana (:3000 on the machine's
# routable address, behind the tunnel at /grafana), and as switched on:
#   - Loki (127.0.0.1:3100), one tenant per Slurm user, with a Vector receiver
#     (:9880, basic auth) that only takes job logs in from the compute nodes,
#     and the gate (127.0.0.1:$LOKI_GATE_PORT) Grafana reads it through: each
#     user their own jobs, admins all (files/loki_gate.py). Loki and the gate
#     listen on the loopback only.
#   - InfluxDB 1.x (:8086, authenticated) for Slurm's job profiling.
#   - The Grafana team sync (vantage-grafana-teams.timer) and the metering
#     push (Prometheus remote_write as the cluster's client).
# Every setting comes rendered from Terraform; this script installs and starts.
# shellcheck disable=SC1091,SC2086,SC2034 # APT_WAIT splits into options; CHANGED and RESTART_MARKER are read by lib.sh
. "$(dirname "$0")/lib.sh"

STATE="$STATE_DIR/monitoring"
GRAFANA_ENV=/etc/grafana/vantage-agents.env
# An earlier release's: the organization mapping for the job logs organization.
OLD_GRAFANA_ORGS_ENV=/etc/grafana/vantage-agents-orgs.env
FILES="$STATE/files"
ADDR=$(routable_address)

preflight_base
[ -n "$ADDR" ] || die "could not find this machine's routable address for Grafana to listen on."
install -d -m 0700 -o root -g root "$STATE"
note_path() {
  grep -qxF "$1" "$FILES" 2>/dev/null || echo "$1" >>"$FILES"
}
# Settings rendered with @ADDR@ where the machine's own address goes.
with_addr() {
  sed "s|@ADDR@|$ADDR|g" "$HERE/$1" >"$HERE/$1.final"
  echo "$HERE/$1.final"
}

# ---- Packages --------------------------------------------------------------------

apt_install_noted "$STATE/apt" ca-certificates curl

# ---- Prometheus --------------------------------------------------------------------

setup_prometheus() {
  local tarball="$STAGING_DIR/prometheus-$PROMETHEUS_VERSION.tar.gz"
  system_user_noted "$STATE" prometheus
  CHANGED=0
  RESTART_MARKER="$STATE/prometheus.restart-pending"
  fetch_pinned "$PROMETHEUS_URL" "$PROMETHEUS_SHA256" "$tarball"
  note_path "$tarball"
  if [ "$(cat /opt/prometheus/.version 2>/dev/null)" != "$PROMETHEUS_VERSION" ]; then
    rm -rf /opt/prometheus.new
    install -d -m 0755 /opt/prometheus.new
    tar -xzf "$tarball" -C /opt/prometheus.new --strip-components=1
    echo "$PROMETHEUS_VERSION" >/opt/prometheus.new/.version
    rm -rf /opt/prometheus
    mv /opt/prometheus.new /opt/prometheus
    mark_changed
  fi
  note_path /opt/prometheus
  install -d -m 0755 -o prometheus -g prometheus /etc/prometheus /etc/prometheus/rules /var/lib/prometheus
  note_path /etc/prometheus
  note_path /var/lib/prometheus
  install_file "$HERE/prometheus.yml" /etc/prometheus/prometheus.yml 0640 root prometheus
  if [ "$METERING" = true ]; then
    printf '%s' "$CLIENT_SECRET" >"$HERE/metering-secret"
    install_file "$HERE/metering-secret" /etc/prometheus/metering-client-secret 0640 root prometheus
  else
    rm -f /etc/prometheus/metering-client-secret
  fi
  cat >"$HERE/prometheus.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Prometheus
After=network-online.target
Wants=network-online.target

[Service]
User=prometheus
Group=prometheus
WorkingDirectory=/opt/prometheus
ExecStart=/opt/prometheus/prometheus --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/var/lib/prometheus --storage.tsdb.retention.time=$PROMETHEUS_RETENTION --web.listen-address=127.0.0.1:9090 --web.enable-lifecycle
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
  unit_noted "$STATE" "$HERE/prometheus.service" /etc/systemd/system/prometheus.service
  /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml >/dev/null \
    || die "Prometheus refuses its configuration: /opt/prometheus/promtool check config /etc/prometheus/prometheus.yml"
  systemctl daemon-reload
  start_service prometheus.service
}

# ---- Loki and its receiver ------------------------------------------------------------

setup_loki() {
  local zip="$STAGING_DIR/loki-$LOKI_VERSION.zip"
  system_user_noted "$STATE" loki
  CHANGED=0
  RESTART_MARKER="$STATE/loki.restart-pending"
  fetch_pinned "$LOKI_URL" "$LOKI_SHA256" "$zip"
  note_path "$zip"
  if [ ! -x /opt/loki/loki ] || [ "$(cat /opt/loki/.version 2>/dev/null)" != "$LOKI_VERSION" ]; then
    install -d -m 0755 /opt/loki
    python3 -I -c 'import sys, zipfile; z = zipfile.ZipFile(sys.argv[1]); open(sys.argv[2], "wb").write(z.read("loki-linux-amd64"))' "$zip" /opt/loki/loki.new
    chmod 0755 /opt/loki/loki.new
    mv /opt/loki/loki.new /opt/loki/loki
    echo "$LOKI_VERSION" >/opt/loki/.version
    mark_changed
  fi
  note_path /opt/loki
  install -d -m 0750 -o loki -g loki /var/lib/loki
  install -d -m 0755 -o root -g root /etc/loki
  note_path /var/lib/loki
  note_path /etc/loki
  install_file "$HERE/loki.yaml" /etc/loki/loki.yaml 0644 root root
  cat >"$HERE/loki.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Loki, the store of Slurm job logs
After=network-online.target

[Service]
User=loki
Group=loki
ExecStart=/opt/loki/loki -config.file=/etc/loki/loki.yaml
Restart=on-failure
RestartSec=10
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/loki
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  unit_noted "$STATE" "$HERE/loki.service" /etc/systemd/system/loki.service
  systemctl daemon-reload
  start_service loki.service
  wait_http http://127.0.0.1:3100/ready loki.service
}

setup_log_receiver() {
  system_user_noted "$STATE" vector-receiver
  system_user_noted "$STATE" loki-gate
  CHANGED=0
  RESTART_MARKER="$STATE/receiver.restart-pending"
  install_vector "$FILES"
  install -d -m 0750 -o root -g vector-receiver /etc/vantage-log-receiver
  install -d -m 0750 -o vector-receiver -g vector-receiver /var/lib/vantage-log-receiver
  # The tenants the receiver wrote to, one file each: the gate reads the names.
  install -d -m 0750 -o vector-receiver -g loki-gate "$LOG_TENANTS_DIR"
  # Logs written before Loki had tenants are in its default one, "fake":
  # admins keep reading them until they expire.
  if [ -d /var/lib/loki/chunks/fake ] && [ ! -e "$LOG_TENANTS_DIR/fake" ]; then
    install -m 0640 -o vector-receiver -g loki-gate /dev/null "$LOG_TENANTS_DIR/fake"
  fi
  note_path /etc/vantage-log-receiver
  note_path /var/lib/vantage-log-receiver
  note_path "$LOG_TENANTS_DIR"
  install_file "$(with_addr log-receiver.yaml)" /etc/vantage-log-receiver/vector.yaml 0640 root vector-receiver
  cat >"$HERE/receiver.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Receive Slurm job logs from the compute nodes for Loki
After=network-online.target loki.service
Wants=network-online.target

[Service]
User=vector-receiver
Group=vector-receiver
Environment=VECTOR_DATA_DIR=/var/lib/vantage-log-receiver
ExecStartPre=/opt/vector/bin/vector validate --no-environment --config-yaml /etc/vantage-log-receiver/vector.yaml
ExecStart=/opt/vector/bin/vector --config-yaml /etc/vantage-log-receiver/vector.yaml
Restart=on-failure
RestartSec=10
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/lib/vantage-log-receiver $LOG_TENANTS_DIR
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  unit_noted "$STATE" "$HERE/receiver.service" /etc/systemd/system/vantage-log-receiver.service
  systemctl daemon-reload
  start_service vantage-log-receiver.service
}

# ---- InfluxDB 1.x (job profiling) ------------------------------------------------------

# Credentials and queries with passwords in them go to curl through files and
# stdin, never on its command line, where any local user could read them.
as_user() {
  local f="$HERE/curl.$1"
  printf 'user = "%s:%s"\n' "$1" "$2" >"$f"
  echo "$f"
}

# InfluxDB answers a statement that fails with 200 and an "error" in the body.
# influx_query QUERY [quiet]: quiet leaves out curl's error, for a probe
# whose failure is expected.
influx_query() {
  local out show=-S
  [ "${2:-}" = quiet ] && show=
  out=$(printf '%s' "$1" | curl -fs $show -XPOST http://127.0.0.1:8086/query -K "$(as_user admin "$INFLUX_ADMIN_PASSWORD")" --data-urlencode q@-) || return 1
  ! grep -q '"error"' <<<"$out"
}

setup_influxdb() {
  local deb="$STAGING_DIR/influxdb_$INFLUXDB_VERSION.deb"
  CHANGED=0
  RESTART_MARKER="$STATE/influxdb.restart-pending"
  fetch_pinned "$INFLUXDB_URL" "$INFLUXDB_SHA256" "$deb"
  note_path "$deb"
  if [ "$(dpkg-query -W -f='${Version}' influxdb 2>/dev/null)" != "$INFLUXDB_VERSION" ]; then
    install -d -m 0700 "$STATE/influx"
    if [ ! -f "$STATE/influx/packages" ]; then
      installed_packages >"$STATE/influx/dpkg.before"
      if dpkg-query -W -f='${Status}' influxdb 2>/dev/null | grep -q 'install ok installed'; then
        echo "" >"$STATE/influx/packages"
      else
        echo influxdb >"$STATE/influx/packages"
      fi
    fi
    install_notes_before "$STATE/influx"
    DEBIAN_FRONTEND=noninteractive apt-get $APT_WAIT install -y -qq -o Dpkg::Options::=--force-confold "$deb"
    install_notes_after "$STATE/influx"
    mark_changed
  fi
  install_file "$HERE/influxdb.conf" /etc/influxdb/influxdb.conf 0644 root root
  systemctl enable influxdb.service
  start_service influxdb.service
  wait_http http://127.0.0.1:8086/ping influxdb.service
  # The admin is the module's alone, on this machine: a random password kept in
  # a root-only file. The first admin may be created without credentials;
  # afterwards only with them.
  if [ ! -s "$STATE/influx-admin-password" ]; then
    (umask 077 && python3 -I -c 'import secrets; print(secrets.token_hex(24))' >"$STATE/influx-admin-password")
  fi
  INFLUX_ADMIN_PASSWORD=$(cat "$STATE/influx-admin-password")
  # A fresh InfluxDB has no admin yet, and refuses this with a 403.
  if ! influx_query "SHOW DATABASES" quiet; then
    printf "CREATE USER admin WITH PASSWORD '%s' WITH ALL PRIVILEGES" "$INFLUX_ADMIN_PASSWORD" \
      | curl -fsS -XPOST http://127.0.0.1:8086/query --data-urlencode q@- >/dev/null || true
    influx_query "SHOW DATABASES" || die "InfluxDB already has an admin this module does not know the password of."
  fi
  influx_query "CREATE DATABASE \"$INFLUX_DATABASE\"" || die "could not create the InfluxDB database $INFLUX_DATABASE."
  influx_query "CREATE RETENTION POLICY \"vantage\" ON \"$INFLUX_DATABASE\" DURATION ${PROFILING_RETENTION_DAYS}d REPLICATION 1 DEFAULT" \
    || influx_query "ALTER RETENTION POLICY \"vantage\" ON \"$INFLUX_DATABASE\" DURATION ${PROFILING_RETENTION_DAYS}d DEFAULT" \
    || die "could not set the profiling retention on $INFLUX_DATABASE."
  local u p
  for u in slurm grafana; do
    if [ "$u" = slurm ]; then p=$INFLUX_SLURM_PASSWORD; else p=$INFLUX_GRAFANA_PASSWORD; fi
    if influx_query "SHOW GRANTS FOR \"$u\""; then
      influx_query "SET PASSWORD FOR \"$u\" = '$p'" || die "could not set the password of the InfluxDB user $u."
    else
      influx_query "CREATE USER \"$u\" WITH PASSWORD '$p'" || die "could not create the InfluxDB user $u."
    fi
  done
  influx_query "GRANT WRITE ON \"$INFLUX_DATABASE\" TO \"slurm\"" || die "could not grant writes to slurm."
  influx_query "GRANT READ ON \"$INFLUX_DATABASE\" TO \"grafana\"" || die "could not grant reads to grafana."
}

# ---- Grafana ------------------------------------------------------------------------

setup_grafana() {
  local key=/etc/apt/keyrings/vantage-agents-grafana.asc
  local list=/etc/apt/sources.list.d/vantage-agents-grafana.list
  local pin=/etc/apt/preferences.d/vantage-agents-grafana
  CHANGED=0
  RESTART_MARKER="$STATE/grafana.restart-pending"
  # A Grafana the machine already had is used as it is: no repository, pin,
  # version or admin password of the module's.
  local site=0 other
  if dpkg-query -W -f='${Status}' grafana 2>/dev/null | grep -q 'install ok installed' \
    && [ "$(cat "$STATE/grafana-apt/packages" 2>/dev/null)" != grafana ]; then
    site=1
    install -d -m 0700 "$STATE/grafana-apt"
    if [ ! -f "$STATE/grafana-apt/packages" ]; then
      installed_packages >"$STATE/grafana-apt/dpkg.before"
      echo "" >"$STATE/grafana-apt/packages"
    fi
    say "using the machine's own Grafana $(dpkg-query -W -f='${Version}' grafana) as it is"
  else
    # apt refuses two sources for apt.grafana.com with different keys: one the
    # machine already has is used instead of the module's.
    other=$(grep -rlsE 'apt\.grafana\.com' /etc/apt/sources.list /etc/apt/sources.list.d/ | grep -vxF "$list" || true)
    if [ -n "$other" ]; then
      rm -f "$list" "$key"
    else
      install -d -m 0755 /etc/apt/keyrings
      if [ ! -s "$key" ]; then
        curl -fsSL --retry 3 -o "$key.part" https://apt.grafana.com/gpg.key || die "could not fetch Grafana's apt key."
        mv "$key.part" "$key"
      fi
      echo "deb [signed-by=$key] https://apt.grafana.com stable main" >"$HERE/grafana.list"
      install_file "$HERE/grafana.list" "$list" 0644 root root
      note_path "$key"
      note_path "$list"
    fi
    printf 'Package: grafana\nPin: version %s\nPin-Priority: 1001\n' "$GRAFANA_VERSION" >"$HERE/grafana.pin"
    install_file "$HERE/grafana.pin" "$pin" 0644 root root
    note_path "$pin"
    if [ "$(dpkg-query -W -f='${Version}' grafana 2>/dev/null)" != "$GRAFANA_VERSION" ]; then
      install -d -m 0700 "$STATE/grafana-apt"
      if [ ! -f "$STATE/grafana-apt/packages" ]; then
        installed_packages >"$STATE/grafana-apt/dpkg.before"
        echo grafana >"$STATE/grafana-apt/packages"
      fi
      export DEBIAN_FRONTEND=noninteractive
      apt-get $APT_WAIT update -qq
      install_notes_before "$STATE/grafana-apt"
      # confold: a newer package's /etc/default/grafana-server must not stop at a prompt.
      apt-get $APT_WAIT install -y -qq --allow-downgrades -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold "grafana=$GRAFANA_VERSION" \
        || die "could not install Grafana $GRAFANA_VERSION from apt.grafana.com."
      install_notes_after "$STATE/grafana-apt"
      mark_changed
    fi
  fi

  # The module's settings, in files of their own that a drop-in adds to the
  # unit: /etc/default/grafana-server stays the package's, which its scripts
  # source as sh (the settings are not sh).
  install_file "$(with_addr grafana.env)" "$GRAFANA_ENV" 0640 root grafana
  note_path "$GRAFANA_ENV"
  printf '[Service]\nEnvironmentFile=%s\n' "$GRAFANA_ENV" >"$HERE/grafana-dropin.conf"
  # Only the module's file: the site may have drop-ins of its own here.
  install -d -m 0755 /etc/systemd/system/grafana-server.service.d
  unit_noted "$STATE" "$HERE/grafana-dropin.conf" /etc/systemd/system/grafana-server.service.d/10-vantage-agents.conf
  systemctl daemon-reload
  # An earlier release mapped Grafana admins into a job logs organization.
  if [ -e "$OLD_GRAFANA_ORGS_ENV" ]; then
    rm -f "$OLD_GRAFANA_ORGS_ENV"
    mark_changed
  fi
  # An earlier release of the module kept its settings in /etc/default/grafana-server.
  if grep -qxF '# --- terraform-vantage-agents (managed) BEGIN ---' /etc/default/grafana-server 2>/dev/null; then
    sed -i '/^# --- terraform-vantage-agents (managed) BEGIN ---$/,/^# --- terraform-vantage-agents (managed) END ---$/d' /etc/default/grafana-server
    mark_changed
  fi

  local prov=/etc/grafana/provisioning
  install_file "$HERE/datasources.yaml" "$prov/datasources/vantage-agents.yaml" 0640 root grafana
  install_file "$HERE/dashboard-provider.yaml" "$prov/dashboards/vantage-agents.yaml" 0644 root grafana
  note_path "$prov/datasources/vantage-agents.yaml"
  note_path "$prov/dashboards/vantage-agents.yaml"
  install -d -m 0755 -o root -g grafana /var/lib/vantage-agents-dashboards
  note_path /var/lib/vantage-agents-dashboards
  local d
  for d in "$HERE"/dashboards/*.json; do
    install_file "$d" "/var/lib/vantage-agents-dashboards/$(basename "$d")" 0644 root grafana
  done
  for d in /var/lib/vantage-agents-dashboards/*.json; do
    [ -e "$HERE/dashboards/$(basename "$d")" ] || { rm -f "$d"; mark_changed; }
  done
  # An older version provisioned the job logs dashboard into General from its
  # own directory. Its provider is gone from the file above, and Grafana deletes
  # a dashboard whose provider is gone when it restarts.
  if [ -d "$OLD_JOB_LOGS_DIR" ]; then
    rm -rf "$OLD_JOB_LOGS_DIR"
    mark_changed
  fi
  systemctl enable grafana-server.service
  start_service grafana-server.service

  # The built-in admin, for the team sync and the logs organization only (the
  # login form is off, users sign in with their Vantage token). Grafana starts
  # with admin/admin, which its API takes even so: replaced at once with a
  # random password kept in a root-only file, as the charm does.
  local pw="$STATE/grafana-admin-password" new
  wait_http "http://$ADDR:3000/api/health" grafana-server.service
  if [ -s "$pw" ] && curl -fsS -o /dev/null -K "$(as_user admin "$(cat "$pw")")" "http://$ADDR:3000/api/user"; then
    return 0
  fi
  # The machine's own Grafana keeps its admin password: the module only needs to know it.
  if [ "$site" = 1 ]; then
    if curl -fsS -o /dev/null -K "$(as_user admin admin)" "http://$ADDR:3000/api/user"; then
      (umask 077 && printf 'admin\n' >"$pw")
      return 0
    fi
    die "this machine's own Grafana: the module needs its admin password, and does not change it. Put it in $pw (root only, mode 0600) and apply again."
  fi
  new=$(python3 -I -c 'import secrets; print(secrets.token_urlsafe(32))')
  (umask 077 && printf '%s\n' "$new" >"$pw.new")
  if python3 -I -c 'import json, sys; p = sys.stdin.read().strip(); print(json.dumps({"oldPassword": "admin", "newPassword": p, "confirmNew": p}))' <"$pw.new" \
    | curl -fsS -o /dev/null -X PUT -H 'Content-Type: application/json' -K "$(as_user admin admin)" --data-binary @- "http://$ADDR:3000/api/user/password"; then
    :
  elif runuser -u grafana -- grafana cli --homepath /usr/share/grafana --config /etc/grafana/grafana.ini \
    --configOverrides cfg:default.paths.data=/var/lib/grafana admin reset-admin-password --password-from-stdin <"$pw.new" >/dev/null; then
    :
  else
    rm -f "$pw.new"
    die "could not set Grafana's admin password: it is neither the module's nor the default."
  fi
  mv "$pw.new" "$pw"
  curl -fsS -o /dev/null -K "$(as_user admin "$new")" "http://$ADDR:3000/api/user" \
    || die "Grafana does not take the admin password the module set."
}

# ---- Timers: the team sync ----------------------------------------------------------------

timer_service() {
  local name=$1 desc=$2 exec=$3 env=${4:-}
  cat >"$HERE/$name.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=$desc
After=grafana-server.service

[Service]
Type=oneshot
${env:+EnvironmentFile=$env}
ExecStart=$exec
UNIT
  cat >"$HERE/$name.timer" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=$desc, every minute

[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
UNIT
  unit_noted "$STATE" "$HERE/$name.service" "/etc/systemd/system/$name.service"
  unit_noted "$STATE" "$HERE/$name.timer" "/etc/systemd/system/$name.timer"
  systemctl daemon-reload
  systemctl enable --now "$name.timer"
}

# ---- The Loki gate -----------------------------------------------------------------------

# Grafana's Loki data source reads through it: each user their own jobs'
# tenant, organization Admins every tenant (files/loki_gate.py).
setup_loki_gate() {
  local dir=/opt/vantage-agents/loki-gate
  CHANGED=0
  RESTART_MARKER="$STATE/gate.restart-pending"
  apt_install_noted "$STATE/apt-gate" python3-cryptography
  install -d -m 0755 "$dir"
  note_path "$dir"
  install_file "$HERE/loki_gate.py" "$dir/loki_gate.py" 0755 root root
  cat >"$HERE/loki-gate.service" <<UNIT
# Managed by Terraform (module terraform-vantage-agents).
[Unit]
Description=Let each Grafana user read their own Slurm job logs, admins all
After=network-online.target loki.service grafana-server.service

[Service]
User=loki-gate
Group=loki-gate
ExecStart=/usr/bin/python3 -I $dir/loki_gate.py --listen 127.0.0.1:$LOKI_GATE_PORT --loki http://127.0.0.1:3100 --grafana http://$ADDR:3000 --tenants $LOG_TENANTS_DIR
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
  unit_noted "$STATE" "$HERE/loki-gate.service" /etc/systemd/system/vantage-loki-gate.service
  systemctl daemon-reload
  start_service vantage-loki-gate.service
  wait_http "http://127.0.0.1:$LOKI_GATE_PORT/-/ready" vantage-loki-gate.service
}

# An earlier release kept job logs in a Grafana organization of their own,
# with a timer keeping its members to the server admins. The gate replaces
# both: the timer, its files and the organization go.
retire_log_org() {
  local dir=/opt/vantage-agents/grafana-log-org unit id
  for unit in vantage-grafana-log-org.timer vantage-grafana-log-org.service; do
    if [ -e "/etc/systemd/system/$unit" ]; then
      systemctl disable --now "$unit" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/$unit"
      sed -i "\\|^/etc/systemd/system/$unit\$|d" "$FILES" 2>/dev/null || true
    fi
  done
  systemctl daemon-reload
  if [ -e "$dir" ]; then
    rm -rf "$dir"
    sed -i "\\|^$dir\$|d" "$FILES" 2>/dev/null || true
  fi
  id=$(curl -fs -K "$(as_user admin "$(cat "$STATE/grafana-admin-password")")" "http://$ADDR:3000/api/orgs/name/Slurm%20job%20logs" 2>/dev/null \
    | python3 -I -c 'import json, sys; print(int(json.load(sys.stdin)["id"]))' 2>/dev/null) || id=""
  if [ -n "$id" ]; then
    curl -fsS -o /dev/null -X DELETE -K "$(as_user admin "$(cat "$STATE/grafana-admin-password")")" "http://$ADDR:3000/api/orgs/$id" \
      || die "could not remove the old Slurm job logs organization from Grafana."
    say "removed the old Slurm job logs organization: job logs are in the main organization now"
  fi
}

# The timer starts the Go service only after exporting a valid catalog. Stop
# both writers before changing mode, including when returning to Python.
setup_reconciler() {
  local name=vantage-grafana-reconciler dir=/etc/vantage/grafana-reconciler
  local state=/var/lib/vantage-grafana-teams
  if [ "$GRAFANA_RECONCILER_MODE" = off ] && [ ! -e "$STATE/reconciler" ] && [ "$TEAMS_SYNC" = true ]; then
    return
  fi
  if [ "$GRAFANA_RECONCILER_MODE" != off ]; then
    if [ ! -e "$STATE/reconciler" ] && { [ -e "/usr/bin/$name" ] || systemctl cat "$name.service" >/dev/null 2>&1 || [ -e "$dir" ]; }; then
      die "Refusing to replace an existing $name installation."
    fi
    get_token
    fetch_binary "$name" "$GRAFANA_RECONCILER_VERSION" grafana_reconciler_version
  fi
  if [ -e /etc/systemd/system/vantage-grafana-teams.timer ]; then
    systemctl disable --now vantage-grafana-teams.timer
    systemctl stop vantage-grafana-teams.service
  fi
  if [ -e "$STATE/reconciler" ] && [ -e "/etc/systemd/system/$name.service" ]; then
    systemctl stop "$name.service"
  fi
  if [ "$GRAFANA_RECONCILER_MODE" = off ]; then
    if [ -e "$STATE/reconciler" ]; then
      rm -f "$state/password" "$state/loaded-token"
    fi
    return
  fi
  touch "$STATE/reconciler"
  install -d -m 0755 "$dir"
  install -d -m 0700 "$state"
  note_path "$dir"
  note_path "$state"
  note_path "/usr/bin/$name"
  note_path "$STAGING_DIR/$name"
  install_file "$STAGED" "/usr/bin/$name" 0755 root root
  record_lock "$name" "$GRAFANA_RECONCILER_VERSION" "$SHA"
  install_file "$HERE/ldap-password" "$state/password" 0600 root root
  install_file "$(with_addr reconciler.json)" "$dir/config.yaml" 0644 root root
  unit_noted "$STATE" "$HERE/$name.service" "/etc/systemd/system/$name.service"
  systemctl daemon-reload
}

setup_teams_sync() {
  local dir=/opt/vantage-grafana-teams env=/etc/vantage/grafana-teams/env
  # Nothing here is Grafana's: no restart of it.
  CHANGED=0
  RESTART_MARKER=
  install -d -m 0755 "$dir/grafana_teams" "$dir/grafana_teams/dashboards"
  note_path "$dir"
  local f
  for f in "$HERE"/grafana_teams/*.py; do
    install_file "$f" "$dir/grafana_teams/$(basename "$f")" 0644 root root
  done
  for f in "$HERE"/grafana_teams/dashboards/*; do
    install_file "$f" "$dir/grafana_teams/dashboards/$(basename "$f")" 0644 root root
  done
  install -d -m 0700 /var/lib/vantage-grafana-teams /etc/vantage/grafana-teams
  note_path /var/lib/vantage-grafana-teams
  note_path /etc/vantage/grafana-teams
  install_file "$(with_addr grafana-teams.env)" "$env" 0600 root root
  timer_service vantage-grafana-teams "Mirror Vantage teams into Grafana" \
    "/usr/bin/python3 -m grafana_teams" "$env"
  # Run from the package's directory.
  install -d -m 0755 /etc/systemd/system/vantage-grafana-teams.service.d
  note_path /etc/systemd/system/vantage-grafana-teams.service.d
  printf '[Service]\nWorkingDirectory=%s\n' "$dir" >"$HERE/teams-wd.conf"
  unit_noted "$STATE" "$HERE/teams-wd.conf" /etc/systemd/system/vantage-grafana-teams.service.d/10-workdir.conf
  systemctl daemon-reload
  # The first pass now: a failure is the API's or a team's, and is in the journal;
  # the timer retries every minute.
  if ! systemctl start vantage-grafana-teams.service; then
    [ "$GRAFANA_RECONCILER_MODE" = off ] || die "Inventory export failed. Check journalctl -u vantage-grafana-teams."
    say "the first Grafana team sync failed (journalctl -u vantage-grafana-teams); it runs again every minute"
  fi
}

# ---- Run --------------------------------------------------------------------------

# A feature switched off: its service stops (its data stays until destroy).
switched_off() {
  local unit
  for unit in "$@"; do
    if [ -e "/etc/systemd/system/$unit" ] || systemctl cat "$unit" >/dev/null 2>&1; then
      systemctl disable --now "$unit" >/dev/null 2>&1 || true
    fi
  done
}

setup_prometheus
if [ "$COLLECT_JOB_LOGS" = true ]; then
  setup_loki
  setup_log_receiver
else
  switched_off vantage-loki-gate.service vantage-log-receiver.service loki.service
fi
if [ "$JOB_PROFILING" = true ]; then
  setup_influxdb
else
  switched_off influxdb.service
fi
setup_reconciler
setup_grafana
retire_log_org
if [ "$COLLECT_JOB_LOGS" = true ]; then
  setup_loki_gate
fi
if [ "$TEAMS_SYNC" = true ]; then
  setup_teams_sync
fi
say "monitoring is up: Grafana on $ADDR:3000$([ "$COLLECT_JOB_LOGS" = true ] && echo ", job logs received on $ADDR:9880")"
