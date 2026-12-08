# Runs first on every server (Terraform puts a block that writes /etc/platform.env above this).
set -euo pipefail
exec > >(tee -a /var/log/bootstrap.log) 2>&1

# Small helpers, saved to disk because the timers and drill scripts use them too.
cat > /usr/local/lib/platform.sh <<'EOF'
# shellcheck shell=bash
. /etc/platform.env
export AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""
export PATH="/usr/local/sbin:/usr/local/bin:$PATH"

# secret NAME / config NAME: read one parameter with the server's IAM role
parameter() { aws ssm get-parameter --with-decryption --name "/$PREFIX/$1" --query Parameter.Value --output text; }
secret() { parameter "secret/$1"; }
config() { parameter "config/$1"; }

# imds PATH: instance metadata (IMDSv2, token required)
imds() {
  local token
  token=$(curl -sfX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
  curl -sf -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"
}

# retry COMMAND...: the network or another server may not be ready yet
retry() {
  local i
  for i in $(seq 60); do "$@" && return 0; echo "retry $i: $1" >&2; sleep 5; done
  return 1
}
EOF
. /usr/local/lib/platform.sh

# No SSH at all: access is through SSM Session Manager.
systemctl disable --now sshd || true

# Security updates now and every day. "latest" lets Amazon Linux see newer releases.
echo latest > /etc/dnf/vars/releasever
retry dnf -y upgrade --security
retry dnf -y install dnf-automatic
sed -i -e 's/^upgrade_type.*/upgrade_type = security/' -e 's/^apply_updates.*/apply_updates = yes/' /etc/dnf/automatic.conf
systemctl enable --now dnf-automatic.timer

# mount_data_disk DIR: format the separate data disk once, then mount it on every boot
mount_data_disk() {
  local disk
  retry test -b "$DATA_DISK"
  disk=$(readlink -f "$DATA_DISK")
  blkid "$disk" || mkfs.xfs "$disk"
  mkdir -p "$1"
  echo "UUID=$(blkid -s UUID -o value "$disk") $1 xfs defaults,nofail 0 2" >> /etc/fstab
  systemctl daemon-reload
  mount "$1"
}

# ship_log FILE STREAM: send a log file to CloudWatch Logs
ship_log() {
  retry dnf -y install amazon-cloudwatch-agent
  cat > /opt/aws/amazon-cloudwatch-agent/etc/platform.json <<EOF
{"logs": {"logs_collected": {"files": {"collect_list": [
  {"file_path": "$1", "log_group_name": "/$PREFIX/db", "log_stream_name": "$2-{instance_id}"}
]}}}}
EOF
  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s \
    -c file:/opt/aws/amazon-cloudwatch-agent/etc/platform.json
}

# every NAME SCHEDULE: run /usr/local/sbin/NAME on a systemd timer
every() {
  cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$1
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/$1
EOF
  cat > "/etc/systemd/system/$1.timer" <<EOF
[Unit]
Description=$1 timer
[Timer]
OnCalendar=$2
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$1.timer"
}
