#!/usr/bin/env bash
# Federate the two ambient meshes (multi-primary, multi-network):
#   1. Deploy an east-west gateway per cluster for cross-network data traffic.
#   2. Give each istiod read access to the other cluster's API server (remote
#      secret) so it can discover remote endpoints.
#
# EKS gotcha: `istioctl create-remote-secret` by default emits a kubeconfig
# that uses the `aws eks get-token` exec plugin — which istiod cannot run
# in-cluster. We bootstrap the remote secret with a token-auth kubeconfig
# (BOOTSTRAP_TTL, default 12h); 02b-rotate-remote-secrets.sh then keeps it
# fresh with short-lived tokens, so no long-lived credential is ever stored.
source "$(dirname "$0")/lib.sh"

# --- 1. East-west gateways ----------------------------------------------------
# AMBIENT east-west gateway. Ambient carries cross-network traffic over HBONE
# (double-HBONE) on port 15008 via a Gateway API resource of class
# `istio-east-west` — NOT the sidecar-era gen-eastwest-gateway.sh / SNI-15443
# recipe. Two prerequisites the sidecar path does not need:
#   (a) the Gateway API EXPERIMENTAL channel CRDs (the HBONE listener protocol
#       and the istio-east-west class are experimental in Istio 1.31);
#   (b) istiod started with AMBIENT_ENABLE_MULTI_NETWORK=true (see manifests/).
install_gwapi_experimental() {
  local ctx="$1"
  log "[$ctx] Gateway API experimental CRDs ($GWAPI_VERSION, SHA-256 verified)"
  kubectl --context "$ctx" apply -f "$(fetch_verified "$GWAPI_MANIFEST" "$GWAPI_SHA256")"
}

# Each east-west gateway load balancer accepts traffic only from the peer
# cluster's NAT egress IPs. Port 15008 only accepts mesh mTLS, but it should
# not be reachable from the whole internet. The restriction is in place before
# the load balancer is created (Istio applies the `service` patch from the
# ConfigMap referenced in spec.infrastructure.parametersRef), and the script
# stops if it cannot find the peer's NAT IPs instead of leaving it open.
# nat_ips() is defined in lib.sh.
ew_gateway() {
  local ctx="$1" net="$2" peer_cluster="$3" peer_region="$4" ranges="" ip
  for ip in $(nat_ips "$peer_cluster" "$peer_region"); do ranges+="      - ${ip}/32"$'\n'; done
  [[ -n "$ranges" ]] || { echo "[$ctx] no NAT IPs found for $peer_cluster; refusing to create an open east-west gateway" >&2; exit 1; }
  log "[$ctx] ambient east-west gateway (network=$net, HBONE:15008), source ranges: $(echo $ranges | tr -d '-')"
  kubectl --context "$ctx" apply -f - <<EOT
apiVersion: v1
kind: ConfigMap
metadata:
  name: eastwest-gateway-options
  namespace: istio-system
data:
  service: |
    spec:
      loadBalancerSourceRanges:
${ranges}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: istio-eastwestgateway
  namespace: istio-system
  labels:
    topology.istio.io/network: "$net"
spec:
  gatewayClassName: istio-east-west
  infrastructure:
    parametersRef:
      group: ""
      kind: ConfigMap
      name: eastwest-gateway-options
  listeners:
  - name: mesh
    port: 15008
    protocol: HBONE
    tls:
      mode: Terminate # double-HBONE
      options:
        gateway.istio.io/tls-terminate-mode: ISTIO_MUTUAL
EOT
  kubectl --context "$ctx" -n istio-system wait --for=condition=Programmed \
    gateway/istio-eastwestgateway --timeout=300s
}

install_gwapi_experimental "$CL_A_CTX"
install_gwapi_experimental "$CL_B_CTX"
ew_gateway "$CL_A_CTX" "$CL_A_NETWORK" "$CL_B_NAME" "$CL_B_REGION"
ew_gateway "$CL_B_CTX" "$CL_B_NETWORK" "$CL_A_NAME" "$CL_A_REGION"

# --- 2. Cross-cluster endpoint discovery (EKS-safe remote secrets) ------------
# Bootstrap token for istio-reader-service-account (rotated by 02b afterwards).
remote_secret() {
  local src_ctx="$1" src_name="$2" dst_ctx="$3" src_region="$4" src_cluster="$5"
  log "[$src_ctx] mint SA token; register into [$dst_ctx]"
  # istioctl already creates the istio-reader-service-account SA on install.
  local server token ca
  server=$(aws eks describe-cluster --name "$src_cluster" --region "$src_region" --query "cluster.endpoint" --output text)
  ca=$(aws eks describe-cluster --name "$src_cluster" --region "$src_region" --query "cluster.certificateAuthority.data" --output text)
  token=$(kubectl --context "$src_ctx" -n istio-system create token istio-reader-service-account --duration="${BOOTSTRAP_TTL:-12h}")
  # Build a self-contained kubeconfig (token auth, no exec plugin) and wrap it
  # as the Istio remote secret the destination istiod consumes. The manifest
  # goes to kubectl through stdin, so the token is never written to disk, and
  # server-side apply keeps it out of the last-applied-configuration annotation.
  kubectl --context "$dst_ctx" apply --server-side --force-conflicts -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: istio-remote-secret-${src_name}
  namespace: istio-system
  labels:
    istio/multiCluster: "true"
  annotations:
    networking.istio.io/cluster: ${src_name}
stringData:
  ${src_name}: |
    apiVersion: v1
    kind: Config
    clusters:
    - name: ${src_name}
      cluster:
        server: ${server}
        certificate-authority-data: ${ca}
    users:
    - name: ${src_name}
      user:
        token: ${token}
    contexts:
    - name: ${src_name}
      context:
        cluster: ${src_name}
        user: ${src_name}
    current-context: ${src_name}
EOF
}
remote_secret "$CL_A_CTX" "$CL_A_NAME" "$CL_B_CTX" "$CL_A_REGION" "$CL_A_NAME"
remote_secret "$CL_B_CTX" "$CL_B_NAME" "$CL_A_CTX" "$CL_B_REGION" "$CL_B_NAME"

log "Federation applied. Verify with: $ISTIO_HOME/bin/istioctl --context $CL_A_CTX remote-clusters"
