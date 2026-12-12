
#!/usr/bin/env bash

minikube start \
  --profile=kubernetes-ha \
  --driver=docker \
  --ha \
  --cpus=2 \
  --memory=8192 \
  --container-runtime=containerd \
  --kubernetes-version=v1.37.4 \
  --cni=flannel
