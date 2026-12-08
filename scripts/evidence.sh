#!/bin/bash
# Collect command output for the report into evidence/cloud/*.txt (the platform must be running).
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."
mkdir -p evidence/cloud
URL=$(app_url)
PRIMARY=${PRIMARY:-postgres-a} # after a failover: PRIMARY=postgres-b scripts/evidence.sh

# save NAME COMMAND...: keep going if one check fails, its error is evidence too
save() {
  local name=$1
  shift
  echo "== $name"
  { echo "# $PREFIX, $(date -u '+%F %T') UTC"; "$@" 2>&1 || true; } > "evidence/cloud/$name.txt"
}
kube() { run_on k3s-server "export KUBECONFIG=/etc/rancher/k3s/k3s.yaml PATH=\$PATH:/usr/local/bin; $1"; }
# psql as one of the limited roles, with the password from Parameter Store
as_role() { echo ". /usr/local/lib/platform.sh; export PGPASSWORD=\$(secret db_$1); psql -h 127.0.0.1 -U $1 -d campus -c \"$2\" 2>&1"; }

save 01-nodes kube "kubectl get nodes -L topology.kubernetes.io/zone -o wide"
save 02-pods kube "kubectl -n app get pods -o wide; kubectl -n app get hpa,ingress,svc,pdb,cronjob; kubectl -n monitoring get pods -o wide"
save 03-rollout kube "kubectl -n app rollout history deployment/app"
save 04-secret-files kube "kubectl -n app exec deploy/app -- sh -c 'id; ls -lL /run/secrets/app'"
save 05-hardening-node run_on k3s-server "systemctl status k3s --no-pager | head -8; ss -tulpn; systemctl is-enabled sshd dnf-automatic.timer"
save 06-hardening-db run_on "$PRIMARY" "systemctl status postgresql --no-pager | head -12; ss -tulpn; systemctl is-enabled sshd dnf-automatic.timer; lsblk; df -h /var/lib/pgsql"
save 07-replication run_on "$PRIMARY" "cd /; runuser -u postgres -- psql -c 'select client_addr, state, sync_state, replay_lag from pg_stat_replication' -c 'select version()'"
save 08-roles-denied run_on "$PRIMARY" "$(as_role app_rw 'drop table items'); $(as_role app_rw 'create table hack (id int)'); $(as_role app_ro 'select count(*) from items'); $(as_role app_ro "delete from items")"
save 09-weak-password-db run_on "$PRIMARY" "cd /; runuser -u postgres -- psql -c 'show passwordcheck.min_password_length'; runuser -u postgres -- psql -c \"alter role app_ro password 'Short1'\" 2>&1"
save 10-weak-password-app curl -sk -X POST "$URL/api/admin/check-password" -H 'content-type: application/json' -d '{"password":"Short1"}'
save 11-restore-test run_on "$PRIMARY" "/usr/local/sbin/pg-backup && /usr/local/sbin/pg-restore-test"
save 12-backups aws s3 ls --recursive "s3://$PREFIX-data/backups/"
save 13-snapshots aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:Snapshot,Values=$PREFIX" --output table \
  --query 'Snapshots[].[StartTime,VolumeId,Encrypted,State]'
save 14-bucket bash -c "for q in versioning lifecycle-configuration encryption; do aws s3api get-bucket-\$q --bucket $PREFIX-data; done; aws s3api get-public-access-block --bucket $PREFIX-data"
save 15-security-groups aws ec2 describe-security-group-rules --filters "Name=tag:Project,Values=$PREFIX" --output table \
  --query 'SecurityGroupRules[].[GroupId,IsEgress,IpProtocol,FromPort,CidrIpv4,ReferencedGroupInfo.GroupId,Description]'
save 16-clickhouse run_on clickhouse "clickhouse-client --query 'select toStartOfHour(ts) hour, action, count() from campus.events group by all order by all format PrettyCompact'"
save 17-site curl -sk -i "$URL/info"
save 18-alarms aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX" --output table --query 'MetricAlarms[].[AlarmName,Threshold,StateValue]'

# Signed URL: works now, expired after 60 seconds
signed_url() {
  local id link
  id=$(curl -sk -X POST "$URL/api/items" -H 'content-type: application/json' -d '{"title":"Signed URL test"}' | sed 's/.*"id":\([0-9]*\).*/\1/')
  echo "catalogue" | curl -sk -o /dev/null -F 'file=@-;filename=catalogue.txt' "$URL/api/items/$id/attachment"
  link=$(curl -sk -o /dev/null -w '%{redirect_url}' "$URL/api/items/$id/attachment")
  echo "link: ${link%%\?*}?..."
  echo "now:              HTTP $(curl -s -o /dev/null -w '%{http_code}' "$link")"
  echo "without signature: HTTP $(curl -s -o /dev/null -w '%{http_code}' "${link%%\?*}")"
  sleep 65
  echo "after 65 seconds: HTTP $(curl -s -o /dev/null -w '%{http_code}' "$link")"
}
save 19-signed-url signed_url

# One request id through Traefik and the app
request_id() {
  local id query
  id=trace-$(date +%s)
  curl -sk -o /dev/null -H "x-request-id: $id" "$URL/api/items"
  sleep 45
  query=$(aws logs start-query --log-group-name "/$PREFIX/pods" --start-time $(($(date +%s) - 600)) --end-time "$(date +%s)" \
    --query-string "fields @timestamp, @logStream, @message | filter @message like /$id/ | sort @timestamp asc" --query queryId --output text)
  sleep 8
  # the repository is public: hide the address of my laptop
  aws logs get-query-results --query-id "$query" | sed -E 's/(ClientHost[^0-9]*)[0-9.]+/\1my-laptop/'
}
save 20-request-id request_id
echo "done: evidence/cloud"
