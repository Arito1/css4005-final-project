# PostgreSQL server. The same script builds the primary and the replica:
# the parameter config/db_primary_ip decides which one this machine becomes.
mount_data_disk /var/lib/pgsql
retry dnf -y install postgresql18-server postgresql18-contrib

# ---- pg-bootstrap: fill an empty data directory, then start ----
cat > /usr/local/sbin/pg-bootstrap <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
cd /
D=/var/lib/pgsql/data
PRIMARY=$(config db_primary_ip)

if [ ! -s $D/PG_VERSION ] && [ "$PRIMARY" = "$MY_IP" ]; then
  echo "new primary"
  runuser -u postgres -- initdb -D $D --auth=peer --data-checksums --encoding=UTF8 --locale=C.UTF-8
  # certificate for TLS between the app and the database
  runuser -u postgres -- openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=$PREFIX-db" \
    -keyout $D/server.key -out $D/server.crt
  chmod 600 $D/server.key
  cat >> $D/postgresql.conf <<CONF
listen_addresses = '*'
ssl = on
password_encryption = 'scram-sha-256'
shared_preload_libraries = 'passwordcheck'
passwordcheck.min_password_length = $PASSWORD_MIN_LENGTH
wal_level = replica
max_wal_senders = 5
wal_keep_size = '1GB'
max_connections = 100
log_connections = on
log_min_duration_statement = 500
CONF
  # who may connect: the app tier to "campus", the DB tier for replication, always over TLS
  {
    echo "local all postgres peer"
    echo "hostssl campus app_rw,app_ro,admin 127.0.0.1/32 scram-sha-256"
    for c in $APP_CIDRS; do echo "hostssl campus app_rw,app_ro,admin $c scram-sha-256"; done
    for c in $DB_CIDRS; do echo "hostssl replication replicator $c scram-sha-256"; done
  } > $D/pg_hba.conf
  systemctl start postgresql
  # passwords travel through the environment, never through the command line or a file
  ADMIN_PW=$(secret db_admin) RW_PW=$(secret db_app_rw) RO_PW=$(secret db_app_ro) REPL_PW=$(secret db_replicator)
  export ADMIN_PW RW_PW RO_PW REPL_PW
  if ! runuser -u postgres -- psql -v ON_ERROR_STOP=1 -f /usr/local/share/postgres_init.sql; then
    # leave nothing half-made behind, so that the next attempt starts clean
    systemctl stop postgresql
    rm -rf "${D:?}"/*
    exit 1
  fi
elif [ ! -s $D/PG_VERSION ]; then
  echo "new replica of $PRIMARY"
  install -o postgres -g postgres -m 600 /dev/null /var/lib/pgsql/.pgpass
  echo "*:5432:replication:replicator:$(secret db_replicator)" > /var/lib/pgsql/.pgpass
  # -R writes standby.signal and the connection settings for streaming replication
  retry runuser -u postgres -- pg_basebackup -D $D -R -X stream --checkpoint=fast \
    -d "host=$PRIMARY user=replicator sslmode=require passfile=/var/lib/pgsql/.pgpass"
fi
systemctl enable --now postgresql
EOF

# ---- pg-guard: fencing. A former primary that comes back must not accept writes ----
cat > /usr/local/sbin/pg-guard <<'EOF'
#!/bin/bash
. /usr/local/lib/platform.sh
[ -f /var/lib/pgsql/data/standby.signal ] && exit 0
PRIMARY=$(config db_primary_ip)
[ "$PRIMARY" = "$MY_IP" ] && exit 0
echo "REFUSING TO START: this node ($MY_IP) is not the current primary ($PRIMARY). Run pg-rejoin."
exit 1
EOF
mkdir -p /etc/systemd/system/postgresql.service.d
cat > /etc/systemd/system/postgresql.service.d/guard.conf <<'EOF'
[Service]
ExecStartPre=+/usr/local/sbin/pg-guard
Restart=on-failure
RestartSec=15
EOF

# ---- pg-rejoin: turn a former primary into a replica of the new one ----
cat > /usr/local/sbin/pg-rejoin <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
if [ "$(config db_primary_ip)" = "$MY_IP" ]; then echo "this node IS the primary, refusing"; exit 1; fi
systemctl stop postgresql
rm -rf /var/lib/pgsql/data/*
pg-bootstrap
EOF

# ---- pg-backup: logical backup every 10 minutes (RPO is 15) ----
cat > /usr/local/sbin/pg-backup <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
cd /
# only the current primary makes backups, so this keeps working after a failover
[ "$(runuser -u postgres -- psql -Atc 'select pg_is_in_recovery()')" = f ] || exit 0
F=$(mktemp)
trap 'rm -f "$F"' EXIT
runuser -u postgres -- pg_dump -Fc campus > "$F"
aws s3 cp --only-show-errors "$F" "s3://$BUCKET/backups/postgres/$(date -u +%Y/%m/%d/%H%M).dump"
EOF

# ---- pg-restore-test: restore the newest backup into a fresh database and time it ----
cat > /usr/local/sbin/pg-restore-test <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
cd /
START=$(date +%s)
KEY=$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix backups/postgres/ --query 'sort_by(Contents,&LastModified)[-1].Key' --output text)
echo "restoring $KEY"
F=$(mktemp)
trap 'rm -f "$F"' EXIT
aws s3 cp --only-show-errors "s3://$BUCKET/$KEY" "$F"
runuser -u postgres -- psql -qc 'drop database if exists restore_test' -c 'create database restore_test owner admin'
runuser -u postgres -- pg_restore --exit-on-error -d restore_test < "$F"
for db in campus restore_test; do
  echo "$db: $(runuser -u postgres -- psql -d $db -Atc 'select count(*) from items') items"
done
runuser -u postgres -- psql -qc 'drop database restore_test'
echo "restore took $(($(date +%s) - START)) seconds (RTO is 1 hour)"
EOF

# ---- pg-metrics: what CloudWatch cannot see by itself ----
cat > /usr/local/sbin/pg-metrics <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
cd /
sql() { runuser -u postgres -- psql -Atc "$1"; }
put() { aws cloudwatch put-metric-data --namespace "$PREFIX" --metric-name "$1" --value "$2" "${@:3}"; }
put DiskUsedPercent "$(df --output=pcent /var/lib/pgsql | tr -dc 0-9)" --dimensions "Host=$MY_IP"
if [ "$(sql 'select pg_is_in_recovery()')" = f ]; then
  put Connections "$(sql "select count(*) from pg_stat_activity where datname='campus'")"
  # no connected replica = no data point = the alarm fires (missing data is "breaching")
  LAG=$(sql "select coalesce(extract(epoch from replay_lag), 0) from pg_stat_replication where state='streaming' limit 1")
  if [ -n "$LAG" ]; then put ReplicationLagSeconds "$LAG"; fi
fi
EOF

chmod 755 /usr/local/sbin/pg-*
systemctl daemon-reload
retry pg-bootstrap
every pg-backup '*:0/10'
every pg-metrics '*:*'
ship_log '/var/lib/pgsql/data/log/*.log' postgres
echo "bootstrap finished"
