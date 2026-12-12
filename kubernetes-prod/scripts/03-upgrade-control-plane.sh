#!/usr/bin/env bash
set -Eeuo pipefail

PROFILE="kubernetes-prod"
MASTER="kubernetes-prod"
OLD="v1.36.8"
TARGET="v1.37.4"

BACKUP="$HOME/k8s-backups/$PROFILE/etcd-snapshot-pre-1.37.4.db"

mkdir -p results

k() {
  minikube kubectl -p "$PROFILE" -- "$@"
}

echo "===== CHECK ETCD BACKUP ====="

if [[ ! -s "$BACKUP" ]]; then
  echo "ERROR: etcd snapshot not found: $BACKUP"
  exit 1
fi

echo "etcd snapshot found."

echo "===== DRAIN CONTROL PLANE ====="

k drain "$MASTER" \
  --ignore-daemonsets \
  --pod-selector='!integration-test' \
  --timeout=180s \
  2>&1 | tee results/control-plane-drain.txt

echo "===== DOWNLOAD KUBEADM ====="

minikube ssh -p "$PROFILE" -n "$MASTER" -- "
  set -eu
  cd /tmp

  curl -fsSLo kubeadm \
    https://dl.k8s.io/$TARGET/bin/linux/amd64/kubeadm

  curl -fsSLo kubeadm.sha256 \
    https://dl.k8s.io/$TARGET/bin/linux/amd64/kubeadm.sha256

  printf '%s  %s\n' \"\$(cat kubeadm.sha256)\" kubeadm \
    | sha256sum --check -

  sudo install -m 0755 kubeadm /usr/local/bin/kubeadm-$TARGET
" 2>&1 | tee results/master-kubeadm-download.txt

echo "===== KUBEADM UPGRADE PLAN ====="

minikube ssh -p "$PROFILE" -n "$MASTER" -- "
  sudo env PATH=/var/lib/minikube/binaries/$OLD:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/local/bin/kubeadm-$TARGET upgrade plan $TARGET
" 2>&1 | tee results/kubeadm-upgrade-plan-1.37.4.txt

echo "===== KUBEADM UPGRADE APPLY ====="

minikube ssh -p "$PROFILE" -n "$MASTER" -- "
  sudo env PATH=/var/lib/minikube/binaries/$OLD:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    /usr/local/bin/kubeadm-$TARGET upgrade apply $TARGET --yes
" 2>&1 | tee results/kubeadm-upgrade-apply-1.37.4.txt

echo "===== DOWNLOAD KUBELET AND KUBECTL ====="

minikube ssh -p "$PROFILE" -n "$MASTER" -- "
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
"

echo "===== UPDATE KUBELET SYSTEMD ====="

minikube ssh -p "$PROFILE" -n "$MASTER" -- "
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
" 2>&1 | tee results/master-kubelet-upgrade-1.37.4.txt

echo "===== WAIT FOR MASTER ====="

k wait --for=condition=Ready node/"$MASTER" --timeout=120s

VERSION=$(k get node "$MASTER" \
  -o jsonpath='{.status.nodeInfo.kubeletVersion}')

if [[ "$VERSION" != "$TARGET" ]]; then
  echo "ERROR: unexpected kubelet version: $VERSION"
  exit 1
fi

k uncordon "$MASTER"

k get nodes -o wide \
  | tee results/nodes-after-master-upgrade.txt

echo "Control Plane upgrade completed."
