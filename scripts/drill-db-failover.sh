#!/bin/bash
# Drill: the primary database server dies, the replica takes over. Measures downtime and lost data.
# Afterwards postgres-a is stopped; scripts/db-rejoin.sh brings it back as a replica.
. "$(dirname "$0")/lib.sh"
URL=$(app_url)
OLD=$(instance_id postgres-a)
NEW_IP=$(aws ec2 describe-instances --instance-ids "$(instance_id postgres-b)" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
count() { run_on "$1" "cd /; runuser -u postgres -- psql -d campus -Atc 'select count(*) from items'" | tr -dc 0-9; }

BEFORE=$(count postgres-a)
LOG=$(mktemp)
watch_site "$LOG" &
WATCHER=$!
trap 'kill $WATCHER 2> /dev/null || true' EXIT
sleep 5

START=$(date +%s)
echo "1. stop the primary VM ($OLD). It must be really off before the replica accepts writes"
aws ec2 stop-instances --instance-ids "$OLD" --force --query 'StoppingInstances[0].CurrentState.Name' --output text
aws ec2 wait instance-stopped --instance-ids "$OLD"
echo "2. record the new primary: $NEW_IP"
aws ssm put-parameter --name "/$PREFIX/config/db_primary_ip" --value "$NEW_IP" --overwrite --query Version --output text
echo "3. promote the replica"
run_on postgres-b "cd /; runuser -u postgres -- psql -Atc 'select pg_promote()'"
echo "4. wait for the app"
until [ "$(curl -sk -o /dev/null -m 3 -w '%{http_code}' "$URL/readyz")" = 200 ]; do sleep 1; done
END=$(date +%s)
sleep 5

echo "failover took $((END - START)) seconds (RTO: 3600)"
echo "items before: $BEFORE, after: $(count postgres-b) (lost rows = difference; RPO: 15 minutes)"
site_report "$LOG"
