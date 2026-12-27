#!/usr/bin/env bash
# Point kubectl at both clusters with stable context aliases (use1 / sae1).
source "$(dirname "$0")/lib.sh"

log "Updating kubeconfig for $CL_A_NAME ($CL_A_REGION) -> context $CL_A_CTX"
aws eks update-kubeconfig --name "$CL_A_NAME" --region "$CL_A_REGION" --alias "$CL_A_CTX"

log "Updating kubeconfig for $CL_B_NAME ($CL_B_REGION) -> context $CL_B_CTX"
aws eks update-kubeconfig --name "$CL_B_NAME" --region "$CL_B_REGION" --alias "$CL_B_CTX"

log "Contexts:"
kubectl config get-contexts | grep -E "use1|sae1|CURRENT"
