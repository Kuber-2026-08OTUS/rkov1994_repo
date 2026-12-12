#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"
TARGET="v1.37.4"

mkdir -p results

k() {
    minikube kubectl -p "$PROFILE" -- "$@"
}

echo "===== KUBERNETES VERSION ====="
k version | tee results/kubernetes-version-after-upgrade.txt

echo "===== NODES ====="
k get nodes -o wide | tee results/nodes-after-upgrade.txt

echo "===== PODS ====="
k get pods -A -o wide | tee results/pods-after-upgrade.txt

echo "===== WORKLOADS ====="
k get deployments,daemonsets,statefulsets -A -o wide \
    | tee results/workloads-after-upgrade.txt

echo "===== NODE VALIDATION ====="

for NODE in \
    kubernetes-prod \
    kubernetes-prod-m02 \
    kubernetes-prod-m03 \
    kubernetes-prod-m04
do
    VERSION=$(k get node "$NODE" \
        -o jsonpath='{.status.nodeInfo.kubeletVersion}')

    READY=$(k get node "$NODE" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

    UNSCHEDULABLE=$(k get node "$NODE" \
        -o jsonpath='{.spec.unschedulable}')

    echo "$NODE: version=$VERSION Ready=$READY unschedulable=$UNSCHEDULABLE"

    [[ "$VERSION" == "$TARGET" ]]
    [[ "$READY" == "True" ]]
    [[ "$UNSCHEDULABLE" != "true" ]]
done

echo "===== FLANNEL ====="

k rollout status daemonset/kube-flannel-ds \
    -n kube-flannel --timeout=180s

echo "===== NGINX ====="

k rollout status deployment/nginx --timeout=180s

k get pods -l app=nginx -o wide

echo "All final checks completed successfully."
