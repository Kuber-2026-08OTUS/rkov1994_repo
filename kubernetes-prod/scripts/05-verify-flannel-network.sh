#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"

mkdir -p results

k() {
  minikube kubectl -p "$PROFILE" -- "$@"
}

echo "===== FLANNEL DAEMONSET ====="

k rollout status daemonset/kube-flannel-ds \
  -n kube-flannel --timeout=180s

k get pods -n kube-flannel -o wide \
  | tee results/flannel-pods.txt

echo "===== CREATE NGINX ====="

if ! k get deployment nginx >/dev/null 2>&1; then
  k create deployment nginx --image=nginx:1.27 --replicas=3
fi

if ! k get service nginx >/dev/null 2>&1; then
  k expose deployment nginx --port=80 --type=ClusterIP
fi

k rollout status deployment/nginx --timeout=180s

echo "===== CREATE NETWORK TEST POD ====="

k delete pod network-test --ignore-not-found --wait=true

k run network-test \
  --image=busybox:1.36 \
  --restart=Never \
  --command -- sleep 3600

trap 'k delete pod network-test --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT

k wait --for=condition=Ready pod/network-test --timeout=180s

echo "===== DNS TEST ====="

k exec network-test -- \
  nslookup nginx.default.svc.cluster.local \
  | tee results/network-dns-test.txt

echo "===== HTTP TEST ====="

k exec network-test -- \
  wget -qO- http://nginx \
  | tee results/network-http-test.txt

echo "===== NGINX POD DISTRIBUTION ====="

k get pods -l app=nginx -o wide \
  | tee results/nginx-pods.txt

echo "Network and Flannel tests completed successfully."
