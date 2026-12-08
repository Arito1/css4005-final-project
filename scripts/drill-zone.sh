#!/bin/bash
# Drill: lose zone B of the app tier. The group may use only zone A, zone-B nodes are terminated.
# scripts/drill-zone.sh           run the drill
# scripts/drill-zone.sh restore   use both zones again
. "$(dirname "$0")/lib.sh"
URL=$(app_url)
ASG=$PREFIX-agents
subnet() {
  aws ec2 describe-subnets --filters "Name=tag:Name,Values=$PREFIX-app-${AWS_REGION}$1" --query 'Subnets[0].SubnetId' --output text
}
kube() { run_on k3s-server "export KUBECONFIG=/etc/rancher/k3s/k3s.yaml PATH=\$PATH:/usr/local/bin; $1"; }
SHOW="kubectl get nodes -L topology.kubernetes.io/zone; kubectl -n app get pods -o wide"

if [ "${1:-}" = restore ]; then
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$(subnet a),$(subnet b)"
  echo "both zones are back; new nodes join in about 3 minutes"
  exit 0
fi

echo "--- before"
kube "$SHOW"
LOG=$(mktemp)
watch_site "$LOG" &
WATCHER=$!
trap 'kill $WATCHER 2> /dev/null || true' EXIT

aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$(subnet a)"
NODES=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --output text \
  --query "AutoScalingGroups[0].Instances[?AvailabilityZone=='${AWS_REGION}b'].InstanceId")
echo "--- terminating zone-B nodes: $NODES"
for id in $NODES; do
  aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$id" --no-should-decrement-desired-capacity \
    --query 'Activity.StatusCode' --output text
done
sleep 240
echo "--- after 4 minutes"
kube "$SHOW"
site_report "$LOG"
