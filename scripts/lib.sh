# Shared by the other scripts. Needs the AWS CLI and a signed-in session.
set -euo pipefail
export PREFIX=ci-artur-sapashev-7260
export AWS_REGION=${AWS_REGION:-eu-central-1} AWS_PAGER=""
export MSYS_NO_PATHCONV=1 # Git Bash on Windows must not rewrite /paths
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8 AWS_CLI_OUTPUT_ENCODING=UTF-8 # and the AWS CLI must print UTF-8

# instance_id NAME: k3s-server, postgres-a, postgres-b, clickhouse
instance_id() {
  aws ec2 describe-instances --output text --query 'Reservations[0].Instances[0].InstanceId' \
    --filters "Name=tag:Name,Values=$PREFIX-$1" "Name=instance-state-name,Values=pending,running,stopping,stopped"
}

# wait_command COMMAND_ID INSTANCE_ID: print the output, return an error if the command failed
wait_command() {
  local status
  while true; do
    sleep 3
    status=$(aws ssm get-command-invocation --command-id "$1" --instance-id "$2" --query Status --output text 2> /dev/null || echo Pending)
    case $status in Pending | InProgress | Delayed) ;; *) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$1" --instance-id "$2" --output text \
    --query '[StandardOutputContent, StandardErrorContent]'
  [ "$status" = Success ] || { echo "command status: $status"; return 1; }
}

# run_on NAME 'SHELL COMMANDS': run on a server as root through SSM, no SSH
run_on() {
  local id command
  id=$(instance_id "$1")
  # base64 keeps quotes and new lines intact
  command=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript --query Command.CommandId --output text \
    --parameters "commands=[\"echo $(printf %s "$2" | base64 | tr -d '\n') | base64 -d | bash\"]")
  wait_command "$command" "$id"
}

app_url() {
  echo "https://$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].DNSName' --output text)"
}

# watch_site FILE: one request per second until killed, writes "time status"
watch_site() {
  while true; do
    echo "$(date +%T) $(curl -sk -o /dev/null -m 3 -w '%{http_code}' "$URL/api/items?limit=1")"
    sleep 1
  done > "$1"
}

# site_report FILE: how many answers were not 200, and when
site_report() {
  echo "requests: $(wc -l < "$1"), not 200: $(grep -vc ' 200$' "$1" || true)"
  grep -v ' 200$' "$1" | sed -n '1s/^/first error: /p;$s/^/last error:  /p' || true
}
