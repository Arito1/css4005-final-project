# Shared by the k3s server and the agents.
INSTANCE_ID=$(imds instance-id)
mkdir -p /etc/rancher/k3s /var/lib/rancher/credentialprovider/bin /var/lib/rancher/k3s/agent/etc/kubelet.conf.d

# Lets kubelet pull from ECR with the instance role: no registry password anywhere.
CP=/var/lib/rancher/credentialprovider
retry curl -sfLo $CP/bin/ecr-credential-provider \
  "https://artifacts.k8s.io/binaries/cloud-provider-aws/v1.31.0/linux/$ARCH/ecr-credential-provider-linux-$ARCH"
chmod 755 $CP/bin/ecr-credential-provider
cat > $CP/config.yaml <<'EOF'
apiVersion: kubelet.config.k8s.io/v1
kind: CredentialProviderConfig
providers:
  - name: ecr-credential-provider
    apiVersion: credentialprovider.kubelet.k8s.io/v1
    matchImages: ["*.dkr.ecr.*.amazonaws.com"]
    defaultCacheDuration: 6h
EOF

# When the Auto Scaling group removes a node, let its pods finish their requests first.
cat > /var/lib/rancher/k3s/agent/etc/kubelet.conf.d/10-graceful-shutdown.conf <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
shutdownGracePeriod: 40s
shutdownGracePeriodCriticalPods: 10s
EOF

# Settings for both node types. The zone label is what spreads pods over two zones.
cat > /etc/rancher/k3s/config.yaml <<EOF
node-name: $PREFIX-$INSTANCE_ID
node-label:
  - topology.kubernetes.io/zone=$(imds placement/availability-zone)
EOF

install_k3s() {
  retry curl -sfLo /tmp/k3s.sh "https://raw.githubusercontent.com/k3s-io/k3s/$K3S_VERSION/install.sh"
  INSTALL_K3S_VERSION=$K3S_VERSION INSTALL_K3S_SKIP_SELINUX_RPM=true retry sh /tmp/k3s.sh "$1"
}
