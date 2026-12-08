#!/bin/bash
# scripts/deploy.sh GIT_SHA   put this version on the cluster (the image must be in ECR)
# scripts/deploy.sh rollback  go back to the previous version
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."

SERVER=$(instance_id k3s-server)
if [ "$1" = rollback ]; then
  PARAMETERS="Action=rollback"
else
  aws s3 cp --recursive --only-show-errors k8s "s3://$PREFIX-data/deploy/$1/"
  PARAMETERS="Action=deploy,Tag=$1"
fi
COMMAND=$(aws ssm send-command --instance-ids "$SERVER" --document-name "$PREFIX-deploy" \
  --parameters "$PARAMETERS" --query Command.CommandId --output text)
wait_command "$COMMAND" "$SERVER"
