#!/usr/bin/env bash
# Print the ingress load balancer hostname for each region (the BASE_URL the DLT load
# test targets). Waits for the LoadBalancer to be provisioned.
source "$(dirname "$0")/lib.sh"

get_lb() {
  local ctx="$1"
  # Istio provisions a Service for the Gateway named "<gateway>-<class>".
  kubectl --context "$ctx" -n demo get svc demo-ingress-istio \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null
}

for pair in "$CL_A_CTX:$CL_A_REGION" "$CL_B_CTX:$CL_B_REGION"; do
  ctx="${pair%%:*}"; region="${pair##*:}"
  log "[$ctx / $region] waiting for the ingress load balancer"
  for _ in $(seq 1 40); do
    host="$(get_lb "$ctx" || true)"
    [[ -n "$host" ]] && break
    sleep 15
  done
  echo "$ctx ($region) BASE_URL = http://${host:-<pending>}"
done
