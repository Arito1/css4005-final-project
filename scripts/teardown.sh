#!/bin/bash
# Delete the platform and the snapshots that "terraform destroy" does not know about.
# Terraform asks for confirmation. ALL DATA AND BACKUPS ARE LOST.
. "$(dirname "$0")/lib.sh"
cd "$(dirname "$0")/.."
terraform -chdir=terraform/platform destroy

for id in $(aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:Snapshot,Values=$PREFIX" --query 'Snapshots[].SnapshotId' --output text); do
  echo "deleting snapshot $id"
  aws ec2 delete-snapshot --snapshot-id "$id"
done

echo "Still tagged with Project=$PREFIX (state bucket, registry and CI role belong to terraform/bootstrap;"
echo "terminated instances stay in this list for about an hour):"
aws resourcegroupstaggingapi get-resources --tag-filters "Key=Project,Values=$PREFIX" --query 'ResourceTagMappingList[].ResourceARN' --output table
