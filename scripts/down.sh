#!/usr/bin/env bash
# Deletes the cluster and the load balancer helper (like: eksctl delete cluster).
set -uo pipefail
kind delete cluster --name eks-lab
docker rm -f cloud-provider-kind >/dev/null 2>&1
# Load balancer containers that cloud-provider-kind created
LBS=$(docker ps -aq --filter name=kindccm)
[[ -n "$LBS" ]] && docker rm -f $LBS >/dev/null
rm -rf users
echo "Cleaned up."
