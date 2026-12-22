#!/usr/bin/env bash
# Creates a user with a client certificate, signed through the Kubernetes CSR API.
# This is our stand-in for "an IAM role that has an EKS access entry".
#
# Usage: ./scripts/create-user.sh <name> <group>
#   groups wired up in addons/access-entries.yaml:
#     eks-viewers  -> read-only everywhere   (AmazonEKSViewPolicy)
#     dev-team     -> edit in namespace shop (AmazonEKSEditPolicy, namespace scope)
set -euo pipefail

NAME="${1:?usage: create-user.sh <name> <group>}"
GROUP="${2:?usage: create-user.sh <name> <group>}"
CLUSTER=eks-lab
DIR="users"
mkdir -p "$DIR"

# 1. Private key + certificate signing request. CN = user name, O = group.
openssl genrsa -out "$DIR/$NAME.key" 2048 2>/dev/null
openssl req -new -key "$DIR/$NAME.key" -subj "/CN=$NAME/O=$GROUP" -out "$DIR/$NAME.csr"

# 2. Send the CSR to Kubernetes, approve it, collect the signed certificate.
kubectl delete csr "$NAME" --ignore-not-found >/dev/null
cat <<EOF | kubectl apply -f -
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: $NAME
spec:
  request: $(base64 < "$DIR/$NAME.csr" | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 86400
  usages: ["client auth"]
EOF
kubectl certificate approve "$NAME"

for _ in $(seq 1 20); do
  CERT=$(kubectl get csr "$NAME" -o jsonpath='{.status.certificate}')
  [[ -n "$CERT" ]] && break
  sleep 1
done
[[ -n "${CERT:-}" ]] || { echo "Certificate was not issued"; exit 1; }
echo "$CERT" | base64 -d > "$DIR/$NAME.crt"

# 3. Build a kubeconfig for this user only (like 'aws eks update-kubeconfig' for that role).
SERVER=$(kubectl config view --raw -o jsonpath="{.clusters[?(@.name==\"kind-$CLUSTER\")].cluster.server}")
kubectl config view --raw -o jsonpath="{.clusters[?(@.name==\"kind-$CLUSTER\")].cluster.certificate-authority-data}" \
  | base64 -d > "$DIR/ca.crt"

KC="$DIR/$NAME.kubeconfig"
rm -f "$KC"
kubectl --kubeconfig "$KC" config set-cluster "$CLUSTER" --server="$SERVER" \
  --certificate-authority="$DIR/ca.crt" --embed-certs=true >/dev/null
kubectl --kubeconfig "$KC" config set-credentials "$NAME" \
  --client-certificate="$DIR/$NAME.crt" --client-key="$DIR/$NAME.key" --embed-certs=true >/dev/null
kubectl --kubeconfig "$KC" config set-context "$NAME@$CLUSTER" --cluster="$CLUSTER" --user="$NAME" >/dev/null
kubectl --kubeconfig "$KC" config use-context "$NAME@$CLUSTER" >/dev/null

echo
echo "Created $KC  (user=$NAME, group=$GROUP)"
echo "Try:  kubectl --kubeconfig $KC auth whoami"
echo "      kubectl --kubeconfig $KC auth can-i --list -n shop"
