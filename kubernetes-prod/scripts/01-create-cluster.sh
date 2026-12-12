#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"
K8S_VERSION="v1.36.8"

echo "Creating Minikube Kubernetes cluster..."

minikube start \
  --profile="$PROFILE" \
  --driver=docker \
  --nodes=4 \
  --cpus=2 \
  --memory=2048 \
  --container-runtime=containerd \
  --cni=flannel \
  --kubernetes-version="$K8S_VERSION"

echo "===== CLUSTER NODES ====="
minikube node list -p "$PROFILE"

echo "===== KUBERNETES NODES ====="
minikube kubectl -p "$PROFILE" -- get nodes -o wide

echo "Cluster creation completed."
echo "Bootstrap and node joining are managed internally by Minikube."
