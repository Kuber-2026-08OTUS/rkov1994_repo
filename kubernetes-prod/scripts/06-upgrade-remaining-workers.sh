#!/usr/bin/env bash

set -Eeuo pipefail

PROFILE="kubernetes-prod"
OLD="v1.36.8"
TARGET="v1.37.4"

NODES=(
    kubernetes-prod-m03
    kubernetes-prod-m04
)

RESULTS="results"

mkdir -p "$RESULTS"

LOG="$RESULTS/remaining-workers-upgrade.log"
exec > >(tee -a "$LOG") 2>&1

trap 'echo "ERROR: script failed at line $LINENO. Node remains cordoned if drain was performed."' ERR

k() {
    minikube kubectl -p "$PROFILE" -- "$@"
}

remote() {
    local node="$1"
    local command="$2"

    minikube ssh -p "$PROFILE" -n "$node" -- "$command"
}

wait_for_node_version() {
    local node="$1"
    local version=""
    local ready=""

    echo "Waiting for $node to report $TARGET and Ready..."

    for attempt in $(seq 1 90); do
        version=$(k get node "$node" \
            -o jsonpath='{.status.nodeInfo.kubeletVersion}')

        ready=$(k get node "$node" \
            -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

        if [[ "$version" == "$TARGET" && "$ready" == "True" ]]; then
            echo "$node: version=$version, Ready=$ready"
            return 0
        fi

        sleep 2
    done

    echo "ERROR: $node did not reach version $TARGET and Ready"
    return 1
}

upgrade_worker() {
    local node="$1"

    echo
    echo "======================================================"
    echo "STARTING UPGRADE: $node"
    echo "======================================================"

    local current_version
    local ready
    local unschedulable

    current_version=$(k get node "$node" \
        -o jsonpath='{.status.nodeInfo.kubeletVersion}')

    ready=$(k get node "$node" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

    unschedulable=$(k get node "$node" \
        -o jsonpath='{.spec.unschedulable}')

    if [[ "$current_version" == "$TARGET" ]]; then
        echo "$node already upgraded to $TARGET. Skipping."
        return 0
    fi

    if [[ "$current_version" != "$OLD" ]]; then
        echo "Unexpected version on $node: $current_version"
        return 1
    fi

    if [[ "$ready" != "True" || "$unschedulable" == "true" ]]; then
        echo "$node is not Ready or is already cordoned. Stopping."
        return 1
    fi

    # 1. Save current Pod placement
    k get pods -A -o wide \
        --field-selector "spec.nodeName=$node" \
        | tee "$RESULTS/$node-before-drain.txt"

    # 2. Drain Worker
    echo "===== DRAIN $node ====="

    k drain "$node" \
        --ignore-daemonsets \
        --timeout=180s \
        2>&1 | tee "$RESULTS/$node-drain.txt"

    # 3. Check workloads after eviction
    echo "===== CHECK WORKLOADS ====="

    if k get deployment nginx >/dev/null 2>&1; then
        k rollout status deployment/nginx --timeout=180s
    fi

    if k get deployment coredns -n kube-system >/dev/null 2>&1; then
        k rollout status deployment/coredns \
            -n kube-system --timeout=180s
    fi

    # 4. Prepare new binary directory
    remote "$node" \
        "sudo install -d -m 0755 /var/lib/minikube/binaries/$TARGET"

    # 5. Download and verify binaries
    for component in kubeadm kubelet kubectl; do

        echo "===== INSTALL $component ON $node ====="

        remote "$node" "
            set -eu
            cd /tmp

            curl -fsSLo $component \
              https://dl.k8s.io/$TARGET/bin/linux/amd64/$component

            curl -fsSLo $component.sha256 \
              https://dl.k8s.io/$TARGET/bin/linux/amd64/$component.sha256

            printf '%s  %s\n' \
              \"\$(cat $component.sha256)\" $component \
              | sha256sum --check -

            sudo install -m 0755 $component \
              /var/lib/minikube/binaries/$TARGET/$component
        " 2>&1 | tee "$RESULTS/$node-download-$component.txt"

    done

    remote "$node" "
        sudo install -m 0755 \
          /var/lib/minikube/binaries/$TARGET/kubeadm \
          /usr/local/bin/kubeadm-$TARGET
    "

    # 6. Verify binaries
    remote "$node" "
        sudo /var/lib/minikube/binaries/$TARGET/kubeadm version -o short
        sudo /var/lib/minikube/binaries/$TARGET/kubelet --version
        sudo /var/lib/minikube/binaries/$TARGET/kubectl version --client
    " 2>&1 | tee "$RESULTS/$node-binaries-$TARGET.txt"

    # 7. Run kubeadm upgrade node
    echo "===== KUBEADM UPGRADE NODE: $node ====="

    remote "$node" "
        sudo env PATH=/var/lib/minikube/binaries/$OLD:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
          /usr/local/bin/kubeadm-$TARGET upgrade node
    " 2>&1 | tee "$RESULTS/$node-kubeadm-upgrade-node.txt"

    # 8. Update kubelet systemd configuration
    echo "===== UPDATE KUBELET SYSTEMD: $node ====="

    remote "$node" "
        set -eu

        DROPIN=/etc/systemd/system/kubelet.service.d/10-kubeadm.conf

        if [ ! -f \"\$DROPIN\" ]; then
            echo 'ERROR: kubelet systemd override not found'
            exit 1
        fi

        if [ ! -e \"\${DROPIN}.v1.36.8\" ]; then
            sudo cp -a \"\$DROPIN\" \"\${DROPIN}.v1.36.8\"
        fi

        sudo sed -i \
          's|/var/lib/minikube/binaries/$OLD/kubelet|/var/lib/minikube/binaries/$TARGET/kubelet|g' \
          \"\$DROPIN\"

        sudo grep -q '/var/lib/minikube/binaries/$TARGET/kubelet' \"\$DROPIN\"

        if sudo grep -q '/var/lib/minikube/binaries/$OLD/kubelet' \"\$DROPIN\"; then
            echo 'ERROR: old kubelet path remains'
            exit 1
        fi

        sudo systemctl daemon-reload
        sudo systemctl restart kubelet

        sleep 5

        sudo systemctl is-active kubelet
        sudo /var/lib/minikube/binaries/$TARGET/kubelet --version
        sudo systemctl show kubelet -p ExecStart
    " 2>&1 | tee "$RESULTS/$node-kubelet-upgrade.txt"

    # 9. Wait for correct kubelet version and Ready
    wait_for_node_version "$node"

    # 10. Return Worker to scheduling
    echo "===== UNCORDON $node ====="

    k uncordon "$node" \
        2>&1 | tee "$RESULTS/$node-uncordon.txt"

    # 11. Verify scheduling and node state
    unschedulable=$(k get node "$node" \
        -o jsonpath='{.spec.unschedulable}')

    if [[ "$unschedulable" == "true" ]]; then
        echo "ERROR: $node is still cordoned"
        return 1
    fi

    wait_for_node_version "$node"

    k get node "$node" -o wide \
        | tee "$RESULTS/$node-after-upgrade.txt"

    k get pods -A -o wide \
        | tee "$RESULTS/$node-pods-after-upgrade.txt"

    echo "SUCCESS: $node upgraded to $TARGET"
}

# Initial API check
echo "===== INITIAL CLUSTER STATE ====="
k get nodes -o wide

# Upgrade Workers strictly one by one
for NODE in "${NODES[@]}"; do
    upgrade_worker "$NODE"
done

# Final workload check
echo
echo "===== FINAL CLUSTER STATE ====="

k get nodes -o wide \
    | tee "$RESULTS/nodes-after-worker-upgrades.txt"

k get pods -A -o wide \
    | tee "$RESULTS/pods-after-worker-upgrades.txt"

# Assert all four nodes use target Kubernetes version
for NODE in \
    kubernetes-prod \
    kubernetes-prod-m02 \
    kubernetes-prod-m03 \
    kubernetes-prod-m04
do
    VERSION=$(k get node "$NODE" \
        -o jsonpath='{.status.nodeInfo.kubeletVersion}')

    STATUS=$(k get node "$NODE" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

    if [[ "$VERSION" != "$TARGET" || "$STATUS" != "True" ]]; then
        echo "ERROR: Final verification failed for $NODE"
        exit 1
    fi

    echo "$NODE: $VERSION / Ready"
done

echo
echo "======================================================"
echo "ALL WORKERS SUCCESSFULLY UPGRADED TO $TARGET"
echo "======================================================"
