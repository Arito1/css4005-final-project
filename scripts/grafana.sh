#!/bin/bash
# Open Grafana at http://localhost:3000 through SSM (needs the Session Manager plugin).
# User "admin"; the password is in Parameter Store: /ci-artur-sapashev-7260/secret/grafana_admin
. "$(dirname "$0")/lib.sh"
aws ssm start-session --target "$(instance_id k3s-server)" --document-name AWS-StartPortForwardingSession \
  --parameters portNumber=30300,localPortNumber=3000
