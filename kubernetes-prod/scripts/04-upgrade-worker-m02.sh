#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"
NODE="kubernetes-prod-m02"
OLD="v1.36.8"
TARGET="v1.37.4"

mkdir -p results

k() {
  minikube kubectl -p "$PROFILE" -- "$@"
}

echo "===== PODS BEFORE DRAIN ====="

k get pods -A -o wide \
  --field-selector "spec.nodeName=$NODE" \
  | tee "results/$NODE-before-drain.txt"

echo "===== DRAIN WORKER ====="

k drain "$NODE" \
  --ignore-daemonsets \
  --timeout=180s \
  2>&1 | tee "results/$NODE-drain.txt"

echo "===== DOWNLOAD AND INSTALL BINARIES ====="

minikube ssh -p "$PROFILE" -n "$NODE" -- "
  set -eu
  cd /tmp

  for component in kubeadm kubelet kubectl; do
    curl -fsSLo \$component \
      https://dl.k8s.io/$TARGET/bin/linux/amd64/\$component

    curl -fsSLo \$component.sha256 \
      https://dl.k8s.io/$TARGET/bin/linux/amd64/\$component.sha256

    printf '%s  %s\n' \"\$(cat \$component.sha256)\" \$component \
      | sha256sum --check -
  done

  sudo install -d -m 0755 /var/lib/minikube/binaries/$TARGET

  for component in kubeadm kubelet kubectl; do
    sudo install -m 0755 \$component \
      /var/lib/minikube/binaries/$TARGET/\$component
  done

  sudo install -m 0755 kubeadm \
    /usr/local/bin/kubeadm-$TARGET
" 2>&1 | tee "results/$NODE-binaries-$TARGET.txt"

echo "===== KUBEADM UPGRADE NODE ====="

minikube ssh -p "$PROFILE" -n "$NODE" -- "
  sudo env PATH=/var/lib/minikube/binaries/$OLD:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/local/bin/kubeadm-$TARGET upgrade node
" 2>&1 | tee "results/$NODE-kubeadm-upgrade-node.txt"

echo "===== UPDATE KUBELET SYSTEMD ====="

minikube ssh -p "$PROFILE" -n "$NODE" -- "
  set -eu

  DROPIN=/etc/systemd/system/kubelet.service.d/10-kubeadm.conf

  sudo cp -a \$DROPIN \${DROPIN}.$OLD

  sudo sed -i \
    's|/var/lib/minikube/binaries/$OLD/kubelet|/var/lib/minikube/binaries/$TARGET/kubelet|g' \
    \$DROPIN

  sudo systemctl daemon-reload
  sudo systemctl restart kubelet

  sleep 5

  sudo systemctl is-active kubelet
  sudo /var/lib/minikube/binaries/$TARGET/kubelet --version
" 2>&1 | tee "results/$NODE-kubelet-upgrade.txt"

echo "===== WAIT FOR NODE ====="

k wait --for=condition=Ready node/"$NODE" --timeout=120s

VERSION=$(k get node "$NODE" \
  -o jsonpath='{.status.nodeInfo.kubeletVersion}')

if [[ "$VERSION" != "$TARGET" ]]; then
  echo "ERROR: unexpected kubelet version: $VERSION"
  exit 1
fi

echo "===== UNCORDON WORKER ====="

k uncordon "$NODE"

k get node "$NODE" -o wide \
  | tee "results/$NODE-after-upgrade.txt"

echo "Worker m02 upgrade completed."
