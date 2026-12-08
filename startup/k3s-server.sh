# k3s server: control plane + monitoring. App pods run only on the agents (taint below).
install -m 600 /dev/null /etc/rancher/k3s/agent-token
retry secret k3s_agent_token > /etc/rancher/k3s/agent-token
cat >> /etc/rancher/k3s/config.yaml <<'EOF'
agent-token-file: /etc/rancher/k3s/agent-token
node-taint:
  - CriticalAddonsOnly=true:NoExecute
secrets-encryption: true
write-kubeconfig-mode: "0600"
disable:
  - servicelb
  - local-storage
EOF

# k3s applies this file by itself when it installs Traefik
mkdir -p /var/lib/rancher/k3s/server/manifests
cp /usr/local/share/traefik-config.yaml /var/lib/rancher/k3s/server/manifests/

# ---- platform-deploy: the only thing CI can run here (through the SSM document) ----
cat > /usr/local/sbin/platform-deploy <<'EOF'
#!/bin/bash
# platform-deploy deploy GIT_SHA | platform-deploy rollback
set -euo pipefail
. /usr/local/lib/platform.sh
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
ACTION=$1 TAG=${2:-}

if [ "$ACTION" = rollback ]; then
  kubectl -n app rollout undo deployment/app
  kubectl -n app rollout status deployment/app --timeout=240s
  kubectl -n app rollout history deployment/app
  exit 0
fi

# 1. manifests of exactly this commit
DIR=$(mktemp -d -p /run)
trap 'rm -rf "$DIR"' EXIT
aws s3 cp --recursive --only-show-errors "s3://$BUCKET/deploy/$TAG/" "$DIR/k8s"

# 2. Kubernetes Secrets from Parameter Store (temporary files live in RAM and are removed)
umask 077
mkdir "$DIR/app" "$DIR/grafana"
secret secret_key > "$DIR/app/secret_key"
secret db_app_rw > "$DIR/app/db_password"
echo "clickhouse://analytics:$(secret clickhouse_analytics)@$CLICKHOUSE_IP:8123/campus" > "$DIR/app/clickhouse_url"
secret grafana_admin > "$DIR/grafana/admin_password"
kubectl apply -f "$DIR/k8s/namespaces.yaml"
kubectl -n app create secret generic app-secrets --from-file="$DIR/app" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring create secret generic grafana --from-file="$DIR/grafana" --dry-run=client -o yaml | kubectl apply -f -

# 3. fill in the values that only AWS knows, then apply
kubectl kustomize "$DIR/k8s" | sed \
  -e "s|__IMAGE__|$ECR_URL:$TAG|g" -e "s|__TAG__|$TAG|g" \
  -e "s|__BUCKET__|$BUCKET|g" -e "s|__REGION__|$REGION|g" -e "s|__PREFIX__|$PREFIX|g" \
  -e "s|__DB_HOST_A__|$DB_IP_A|g" -e "s|__DB_HOST_B__|$DB_IP_B|g" | kubectl apply -f -

# 4. wait for the readiness probes; if they never pass, go back and fail the CI job
if ! kubectl -n app rollout status deployment/app --timeout=240s; then
  kubectl -n app get pods -o wide
  kubectl -n app get events --sort-by=.lastTimestamp | tail -15
  echo "NEW VERSION IS NOT READY, rolling back"
  kubectl -n app rollout undo deployment/app || true
  exit 1
fi
kubectl -n app get pods -o wide
EOF

# ---- node-cleanup: forget nodes whose EC2 instance no longer exists ----
cat > /usr/local/sbin/node-cleanup <<'EOF'
#!/bin/bash
set -euo pipefail
. /usr/local/lib/platform.sh
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
kubectl get nodes --no-headers | awk '$2 ~ /^NotReady/ {print $1}' | while read -r node; do
  state=$(aws ec2 describe-instances --filters "Name=instance-id,Values=${node#"$PREFIX"-}" \
    --query 'Reservations[0].Instances[0].State.Name' --output text)
  case $state in terminated | None) kubectl delete node "$node" ;; esac
done
EOF
chmod 755 /usr/local/sbin/platform-deploy /usr/local/sbin/node-cleanup

install_k3s server
every node-cleanup '*:0/2'
echo "bootstrap finished"
