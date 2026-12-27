# Workload: observability add-ons, retail store app, ingress endpoints.
# shellcheck shell=bash disable=SC2034,SC2153

# Prometheus + Kiali from the pinned Istio distribution (demo-grade, not HA).
app_observability_one() {
  side_vars "$1"
  log "[$CTX] Prometheus + Kiali"
  kubectl --context "$CTX" apply -f "$ISTIO_HOME/samples/addons/prometheus.yaml"
  kubectl --context "$CTX" apply -f "$ISTIO_HOME/samples/addons/kiali.yaml"
  kubectl --context "$CTX" -n istio-system rollout status deploy/prometheus --timeout=300s
  kubectl --context "$CTX" -n istio-system rollout status deploy/kiali --timeout=300s
}

# Who may reach the storefront load balancer. Default: this workstation only.
# For the load test, add the load generator's egress IPs, for example
#   INGRESS_ALLOWED_CIDRS="$(curl -s https://checkip.amazonaws.com)/32,203.0.113.10/32"
ingress_ranges() {
  local c out="" cidrs
  IFS=',' read -r -a cidrs <<< "$INGRESS_ALLOWED_CIDRS"
  for c in "${cidrs[@]}"; do
    c="${c//[[:space:]]/}"
    [[ "$c" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || die "invalid CIDR in INGRESS_ALLOWED_CIDRS: '$c'"
    [[ "$c" == "0.0.0.0/0" ]] && warn "INGRESS_ALLOWED_CIDRS opens the storefront to the whole internet"
    out+="      - $c"$'\n'
  done
  printf '%s' "$out"
}

# retail-store-sample-app + global catalog + ingress + waypoint, on one cluster.
app_deploy_one() {
  side_vars "$1"
  local ranges="$2"
  log "[$CTX] namespace demo (ambient) + retail-store-sample-app $RETAIL_VERSION"
  kubectl --context "$CTX" apply -f "$MANIFESTS/app.yaml"
  kubectl --context "$CTX" -n demo apply -f "$(fetch_verified "$RETAIL_MANIFEST" "$RETAIL_SHA256")"
  # The upstream manifest exposes `ui` as a public LoadBalancer Service. The
  # storefront is reached through the Gateway below, so keep `ui` internal.
  kubectl --context "$CTX" -n demo patch svc ui -p '{"spec":{"type":"ClusterIP"}}'
  log "[$CTX] mark '$GLOBAL_SVC' as a global (cross-cluster) service"
  kubectl --context "$CTX" -n demo label svc "$GLOBAL_SVC" istio.io/global=true --overwrite
  log "[$CTX] storefront ingress (Gateway API -> ui), source ranges: $INGRESS_ALLOWED_CIDRS"
  # Created before the Gateway so the load balancer is never open.
  kubectl --context "$CTX" apply -f - <<EOT
apiVersion: v1
kind: ConfigMap
metadata:
  name: ingress-options
  namespace: demo
data:
  service: |
    spec:
      loadBalancerSourceRanges:
${ranges}
EOT
  kubectl --context "$CTX" apply -f "$MANIFESTS/gateway.yaml"
  # Identical waypoint name in both clusters (required for ambient multicluster L7).
  log "[$CTX] waypoint demo-waypoint"
  "$ISTIOCTL" --context "$CTX" waypoint apply -n demo --name demo-waypoint --enroll-namespace --wait
  log "[$CTX] waiting for the retail-store services"
  kubectl --context "$CTX" -n demo rollout status \
    deploy/ui deploy/catalog deploy/carts deploy/orders deploy/checkout --timeout=300s
}

# Ingress hostname of one cluster ("" while the load balancer is pending).
ingress_host() {
  # Istio provisions a Service for the Gateway named "<gateway>-<class>".
  kubectl --context "$1" -n demo get svc demo-ingress-istio \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null
}

cmd_endpoints() {
  local side host
  for side in A B; do
    side_vars "$side"
    for _ in $(seq 1 40); do
      host="$(ingress_host "$CTX" || true)"
      [[ -n "$host" ]] && break
      sleep 15
    done
    echo "$CTX ($REGION) storefront: http://${host:-<pending>}"
  done
}

cmd_app() {
  require_contexts
  ensure_istio
  INGRESS_ALLOWED_CIDRS="${INGRESS_ALLOWED_CIDRS:-$(my_cidr)}"
  local ranges; ranges=$(ingress_ranges)
  phase "App 1/3: Prometheus + Kiali"
  app_observability_one A
  app_observability_one B
  phase "App 2/3: retail store app, global catalog, ingress, waypoint"
  app_deploy_one A "$ranges"
  app_deploy_one B "$ranges"
  phase "App 3/3: storefront endpoints"
  cmd_endpoints
  ok "app deployed to both clusters; '$GLOBAL_SVC' is global"
}

cmd_kiali() {
  local ctx="${1:-$CL_A_CTX}" port="${2:-20001}"
  log "Kiali for $ctx on http://localhost:$port (Ctrl-C to stop)"
  kubectl --context "$ctx" -n istio-system port-forward svc/kiali "$port:20001"
}
