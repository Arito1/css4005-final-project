# k3s agent: joins the cluster at boot. The join token comes from Parameter Store.
install -m 600 /dev/null /etc/rancher/k3s/token
retry secret k3s_agent_token > /etc/rancher/k3s/token
cat >> /etc/rancher/k3s/config.yaml <<EOF
server: https://$SERVER_IP:6443
token-file: /etc/rancher/k3s/token
EOF
install_k3s agent
echo "bootstrap finished"
