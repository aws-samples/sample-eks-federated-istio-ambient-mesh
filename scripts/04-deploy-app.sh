#!/usr/bin/env bash
# Deploy the demo workload (AWS retail-store-sample-app) + ingress to BOTH
# clusters, mark the catalog service global, and create a waypoint proxy
# (identically named in both — required for ambient multicluster L7 routing).
source "$(dirname "$0")/lib.sh"
ensure_istio
ISTIOCTL="$ISTIO_HOME/bin/istioctl"
# Gateway API CRDs (experimental channel) are installed by 02-federate.sh.

# Who may reach the storefront load balancer. Default: this workstation only.
# For the load test, add the egress IPs of the load generator, for example
#   INGRESS_ALLOWED_CIDRS="$(curl -s https://checkip.amazonaws.com)/32,203.0.113.10/32"
INGRESS_ALLOWED_CIDRS="${INGRESS_ALLOWED_CIDRS:-$(my_cidr)}"
ingress_ranges=""
IFS=',' read -r -a _cidrs <<< "$INGRESS_ALLOWED_CIDRS"
for c in "${_cidrs[@]}"; do
  c="${c//[[:space:]]/}"
  [[ "$c" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || { echo "Invalid CIDR in INGRESS_ALLOWED_CIDRS: '$c'" >&2; exit 1; }
  [[ "$c" == "0.0.0.0/0" ]] && echo "WARNING: INGRESS_ALLOWED_CIDRS opens the storefront to the whole internet" >&2
  ingress_ranges+="      - $c"$'\n'
done

deploy_one() {
  local ctx="$1"
  log "[$ctx] namespace demo (ambient) + retail-store-sample-app $RETAIL_VERSION"
  kubectl --context "$ctx" apply -f "$MANIFESTS/app.yaml"
  kubectl --context "$ctx" -n demo apply -f "$(fetch_verified "$RETAIL_MANIFEST" "$RETAIL_SHA256")"
  # The upstream manifest exposes `ui` as a public LoadBalancer Service. The
  # storefront is reached through the Gateway below, so keep `ui` internal.
  kubectl --context "$ctx" -n demo patch svc ui -p '{"spec":{"type":"ClusterIP"}}'
  log "[$ctx] mark '$GLOBAL_SVC' as a global (cross-cluster) service"
  kubectl --context "$ctx" -n demo label svc "$GLOBAL_SVC" istio.io/global=true --overwrite
  log "[$ctx] storefront ingress (Gateway API -> ui), source ranges: $INGRESS_ALLOWED_CIDRS"
  # Created before the Gateway so the load balancer is never open.
  kubectl --context "$ctx" apply -f - <<EOT
apiVersion: v1
kind: ConfigMap
metadata:
  name: ingress-options
  namespace: demo
data:
  service: |
    spec:
      loadBalancerSourceRanges:
${ingress_ranges}
EOT
  kubectl --context "$ctx" apply -f "$MANIFESTS/gateway.yaml"
  log "[$ctx] waypoint (identical name across clusters: demo-waypoint)"
  "$ISTIOCTL" --context "$ctx" waypoint apply -n demo --name demo-waypoint --enroll-namespace --wait
  log "[$ctx] waiting for the retail-store services to become ready"
  kubectl --context "$ctx" -n demo rollout status \
    deploy/ui deploy/catalog deploy/carts deploy/orders deploy/checkout --timeout=300s
}
deploy_one "$CL_A_CTX"
deploy_one "$CL_B_CTX"
log "Retail-store app deployed to both clusters; '$GLOBAL_SVC' is global."
