# ClickHouse server: analytics events written by the app.
mount_data_disk /var/lib/clickhouse
retry curl -sfo /etc/yum.repos.d/clickhouse.repo https://packages.clickhouse.com/rpm/clickhouse.repo
# The repository keeps every old release, so install the latest 25.8 (long-term support) patch.
retry dnf -y install 'clickhouse-server-25.8.*' 'clickhouse-client-25.8.*'

cat > /etc/clickhouse-server/config.d/platform.xml <<'EOF'
<clickhouse>
  <listen_host>0.0.0.0</listen_host>
  <max_server_memory_usage_to_ram_ratio>0.6</max_server_memory_usage_to_ram_ratio>
  <mark_cache_size>134217728</mark_cache_size>
</clickhouse>
EOF

# Only the hash of the password is stored. "analytics" may use one table and nothing else;
# the passwordless "default" user works only from this machine.
HASH=$(secret clickhouse_analytics | tr -d '\n' | sha256sum | cut -d' ' -f1)
install -o clickhouse -g clickhouse -m 400 /dev/null /etc/clickhouse-server/users.d/platform.xml
cat > /etc/clickhouse-server/users.d/platform.xml <<EOF
<clickhouse>
  <users>
    <default>
      <networks replace="replace"><ip>127.0.0.1</ip><ip>::1</ip></networks>
    </default>
    <analytics>
      <password_sha256_hex>$HASH</password_sha256_hex>
      <networks><ip>$VPC_CIDR</ip></networks>
      <profile>default</profile>
      <quota>default</quota>
      <grants><query>GRANT CREATE TABLE, INSERT, SELECT ON campus.events</query></grants>
    </analytics>
  </users>
</clickhouse>
EOF

chown clickhouse:clickhouse /var/lib/clickhouse
systemctl enable clickhouse-server
systemctl restart clickhouse-server
retry clickhouse-client --query "CREATE DATABASE IF NOT EXISTS campus"
ship_log /var/log/clickhouse-server/clickhouse-server.err.log clickhouse
echo "bootstrap finished"
