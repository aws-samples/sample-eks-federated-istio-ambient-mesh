#!/usr/bin/env bash
# Install Istio in ambient mode on BOTH clusters, sharing one root CA so the
# two meshes trust each other (prerequisite for cross-cluster mTLS).
source "$(dirname "$0")/lib.sh"

ensure_istio
ISTIOCTL="$ISTIO_HOME/bin/istioctl"
for cluster in "$CL_A_NAME" "$CL_B_NAME"; do
  [[ -f "$CERTS_DIR/$cluster/cert-chain.pem" ]] || {
    echo "Missing $CERTS_DIR/$cluster: run ./scripts/00b-certs.sh first" >&2; exit 1; }
done

install_one() {
  local ctx="$1" cluster="$2" iop="$3"
  log "[$ctx] create istio-system + shared CA secret (cacerts)"
  kubectl --context "$ctx" create namespace istio-system --dry-run=client -o yaml | kubectl --context "$ctx" apply -f -
  # Label the system namespace with this cluster's network (multi-network).
  local net; net=$([[ "$ctx" == "$CL_A_CTX" ]] && echo "$CL_A_NETWORK" || echo "$CL_B_NETWORK")
  kubectl --context "$ctx" label namespace istio-system "topology.istio.io/network=$net" --overwrite
  # Shared-trust CA: install the per-cluster intermediate signed by the common root.
  if ! kubectl --context "$ctx" -n istio-system get secret cacerts >/dev/null 2>&1; then
    kubectl --context "$ctx" -n istio-system create secret generic cacerts \
      --from-file="$CERTS_DIR/$cluster/ca-cert.pem" \
      --from-file="$CERTS_DIR/$cluster/ca-key.pem" \
      --from-file="$CERTS_DIR/$cluster/root-cert.pem" \
      --from-file="$CERTS_DIR/$cluster/cert-chain.pem"
  fi
  log "[$ctx] istioctl install (ambient, multicluster)"
  "$ISTIOCTL" install --context "$ctx" -f "$iop" -y
}

install_one "$CL_A_CTX" "$CL_A_NAME" "$MANIFESTS/istio-use1.yaml"
install_one "$CL_B_CTX" "$CL_B_NAME" "$MANIFESTS/istio-sae1.yaml"

log "Waiting for istiod on both clusters"
kubectl --context "$CL_A_CTX" -n istio-system rollout status deploy/istiod --timeout=180s
kubectl --context "$CL_B_CTX" -n istio-system rollout status deploy/istiod --timeout=180s
log "Istio ambient installed on both clusters."
