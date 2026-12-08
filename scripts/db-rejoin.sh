#!/bin/bash
# After a failover: start the old primary and rebuild it as a replica of the new one.
. "$(dirname "$0")/lib.sh"
ID=$(instance_id postgres-a)
aws ec2 start-instances --instance-ids "$ID" --query 'StartingInstances[0].CurrentState.Name' --output text
aws ec2 wait instance-status-ok --instance-ids "$ID"
echo "--- the guard refuses to start the old primary by itself:"
run_on postgres-a "journalctl -u postgresql --no-pager | grep REFUSING | tail -1"
echo "--- rebuild it as a replica:"
run_on postgres-a "/usr/local/sbin/pg-rejoin 2>&1 | tail -3"
run_on postgres-b "cd /; runuser -u postgres -- psql -c 'select client_addr, state, replay_lag from pg_stat_replication'"
