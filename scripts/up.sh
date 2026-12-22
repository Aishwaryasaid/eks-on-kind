#!/usr/bin/env bash
# Builds the EKS-shaped kind cluster and installs the "EKS add-ons".
# Run from the repo root:  ./scripts/up.sh
set -euo pipefail

CLUSTER=eks-lab
CTX="kind-${CLUSTER}"
# cloud-provider-kind gives you real LoadBalancer IPs (our stand-in for the AWS LB Controller).
# Check https://github.com/kubernetes-sigs/cloud-provider-kind/releases for a newer tag.
CPK_VERSION="${CPK_VERSION:-v0.6.0}"

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

for t in docker kind kubectl openssl; do
  command -v "$t" >/dev/null || { echo "Missing: $t. Install it first."; exit 1; }
done

step "1/5 Create cluster (like: eksctl create cluster)"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "Cluster $CLUSTER already exists, reusing it."
else
  kind create cluster --config kind/cluster.yaml
fi
kubectl config use-context "$CTX" >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s

step "2/5 Storage: gp3 StorageClass (like the EBS CSI add-on)"
kubectl annotate storageclass standard storageclass.kubernetes.io/is-default-class=false --overwrite
kubectl apply -f addons/storageclass-gp3.yaml

step "3/5 metrics-server (needed for HPA and kubectl top, same as the EKS add-on)"
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
# kind kubelets use self-signed certs, so metrics-server must skip TLS checks. Never do this on EKS.
if ! kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls; then
  kubectl -n kube-system patch deploy metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi
kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s

step "4/5 LoadBalancer support: cloud-provider-kind (stand-in for the AWS Load Balancer Controller)"
if docker ps --format '{{.Names}}' | grep -qx cloud-provider-kind; then
  echo "cloud-provider-kind already running."
else
  docker rm -f cloud-provider-kind >/dev/null 2>&1 || true
  EXTRA=()
  # On macOS/Windows the Docker network is not reachable from your laptop,
  # so ask cloud-provider-kind to publish the LB ports on localhost.
  if [[ "$(uname -s)" != "Linux" ]]; then EXTRA+=(--enable-lb-port-mapping); fi
  docker run -d --name cloud-provider-kind --restart unless-stopped \
    --network kind \
    -v /var/run/docker.sock:/var/run/docker.sock \
    "registry.k8s.io/cloud-provider-kind/cloud-controller-manager:${CPK_VERSION}" ${EXTRA[@]+"${EXTRA[@]}"}
fi

step "5/5 Access entries (RBAC for the 'IAM' users you create with scripts/create-user.sh)"
kubectl apply -f addons/access-entries.yaml

step "Done. Your EKS-shaped cluster:"
kubectl get nodes -L eks.amazonaws.com/nodegroup,topology.kubernetes.io/zone,eks.amazonaws.com/capacityType
cat <<'EOF'

Next:
  kubectl apply -f apps/web.yaml
  kubectl -n shop get svc web -w        # wait for EXTERNAL-IP
  ./scripts/create-user.sh priya dev-team
EOF
