#!/usr/bin/env bash
# Restrict the public EKS API endpoint of each cluster (required step, run it
# after 02b-rotate-remote-secrets.sh).
#
# Each cluster keeps:
#   - the PRIVATE endpoint on, so its own nodes reach the API inside the VPC
#     (they never depend on the public allowlist);
#   - the PUBLIC endpoint, limited to your workstation and the peer cluster's
#     NAT egress IPs (the peer's rotator mints tokens through this endpoint).
#
# Override the workstation CIDR(s) with ADMIN_CIDRS="198.51.100.7/32,...".
source "$(dirname "$0")/lib.sh"

ADMIN_CIDRS="${ADMIN_CIDRS:-$(my_cidr)}"

cidr_list() { # admin CIDRs + the NAT IPs of the given cluster, comma-separated
  local peer_cluster="$1" peer_region="$2" nats
  nats=$(nat_ips "$peer_cluster" "$peer_region" | sed 's#$#/32#' | paste -sd, -)
  [[ -n "$nats" ]] || { echo "No NAT IPs found for $peer_cluster; refusing to restrict (the peer rotator would lose access)" >&2; exit 1; }
  echo "$ADMIN_CIDRS,$nats" | tr -d '[:space:]'
}

restrict() {
  local cluster="$1" region="$2" peer_cluster="$3" peer_region="$4" cidrs current id status
  cidrs=$(cidr_list "$peer_cluster" "$peer_region")
  # shellcheck disable=SC2016 # backticks are a JMESPath literal
  current=$(aws eks describe-cluster --name "$cluster" --region "$region" \
    --query 'cluster.resourcesVpcConfig.[endpointPrivateAccess, join(`,`, sort(publicAccessCidrs))]' --output text)
  if [[ "$current" == "True"$'\t'"$(echo "$cidrs" | tr ',' '\n' | sort | paste -sd, -)" ]]; then
    log "[$cluster] already restricted to $cidrs"
    return
  fi
  log "[$cluster] private endpoint on, public endpoint limited to $cidrs"
  id=$(aws eks update-cluster-config --name "$cluster" --region "$region" \
    --resources-vpc-config "endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$cidrs" \
    --query update.id --output text)
  for _ in $(seq 1 60); do
    status=$(aws eks describe-update --name "$cluster" --region "$region" --update-id "$id" --query update.status --output text)
    case "$status" in
      Successful) log "[$cluster] endpoint update done"; return ;;
      Failed|Cancelled) echo "[$cluster] endpoint update $id: $status" >&2; exit 1 ;;
    esac
    sleep 20
  done
  echo "[$cluster] endpoint update $id still $status after 20 min" >&2; exit 1
}

# Run both in parallel; each update takes a few minutes.
restrict "$CL_A_NAME" "$CL_A_REGION" "$CL_B_NAME" "$CL_B_REGION" & pid_a=$!
restrict "$CL_B_NAME" "$CL_B_REGION" "$CL_A_NAME" "$CL_A_REGION" & pid_b=$!
rc=0; wait "$pid_a" || rc=1; wait "$pid_b" || rc=1
[[ $rc == 0 ]] || exit 1

log "Check: kubectl --context $CL_A_CTX get nodes && kubectl --context $CL_B_CTX get nodes (all Ready)"
log "If your public IP changes, run this script again (or set ADMIN_CIDRS)."
