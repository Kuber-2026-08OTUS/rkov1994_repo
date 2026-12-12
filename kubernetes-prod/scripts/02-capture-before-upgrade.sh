#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"

mkdir -p configs results

k() {
  minikube kubectl -p "$PROFILE" -- "$@"
}

echo "===== NODES ====="
k get nodes -o wide | tee results/nodes-before-upgrade.txt

echo "===== PODS ====="
k get pods -A -o wide | tee results/pods-before-upgrade.txt

echo "===== COMPONENT VERSIONS ====="
{
  for NODE in \
    kubernetes-prod \
    kubernetes-prod-m02 \
    kubernetes-prod-m03 \
    kubernetes-prod-m04
  do
    echo
    echo "========== $NODE =========="

    minikube ssh -p "$PROFILE" -n "$NODE" -- "
      containerd --version
      sudo /var/lib/minikube/binaries/v1.36.8/kubeadm version -o short
      sudo /var/lib/minikube/binaries/v1.36.8/kubelet --version
      sudo /var/lib/minikube/binaries/v1.36.8/kubectl version --client
      sudo systemctl is-active kubelet
    "
  done
} 2>&1 | tee results/components-before-upgrade.txt

echo "===== KUBEADM CONFIG ====="
k get configmap kubeadm-config -n kube-system -o yaml \
  > configs/kubeadm-config-before-upgrade.yaml

echo "===== FLANNEL DAEMONSET ====="
k get daemonset kube-flannel-ds -n kube-flannel -o yaml \
  > configs/flannel-daemonsets.yaml

echo "===== FLANNEL CONFIG ====="
k get configmap kube-flannel-cfg -n kube-flannel -o yaml \
  > configs/flannel-configmaps.yaml

echo "Initial cluster state saved."
