#!/usr/bin/env bash
# Install Prometheus + Kiali on both clusters (mesh observability). Uses the
# version-matched sample addons from the pinned Istio distribution. These are
# demo-grade (not production HA) but ideal for visualising the ambient mesh.
source "$(dirname "$0")/lib.sh"
ensure_istio

install_obs() {
  local ctx="$1"
  log "[$ctx] install Prometheus + Kiali addons"
  kubectl --context "$ctx" apply -f "$ISTIO_HOME/samples/addons/prometheus.yaml"
  kubectl --context "$ctx" apply -f "$ISTIO_HOME/samples/addons/kiali.yaml"
  kubectl --context "$ctx" -n istio-system rollout status deploy/prometheus --timeout=300s
  kubectl --context "$ctx" -n istio-system rollout status deploy/kiali --timeout=300s
}
install_obs "$CL_A_CTX"
install_obs "$CL_B_CTX"

cat <<EOF

Kiali is installed on both clusters. To open the primary-region dashboard:
  kubectl --context $CL_A_CTX -n istio-system port-forward svc/kiali 20001:20001
  open http://localhost:20001
EOF
