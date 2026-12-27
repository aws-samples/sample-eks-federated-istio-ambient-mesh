# Cluster lifecycle: preflight, create, kubeconfig, API restriction, teardown.
# shellcheck shell=bash disable=SC2034,SC2153

# --- preflight -------------------------------------------------------------------
# Read-only checks for what usually breaks a first run.
cmd_preflight() {
  phase "Preflight"
  local t fail=0
  for t in aws eksctl kubectl make openssl curl shasum jq; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t"; else warn "missing: $t"; fail=1; fi
  done
  ((fail == 0)) || die "install the missing tools (README, Prerequisites)"

  local arn; arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null) ||
    die "no AWS credentials (set AWS_PROFILE or configure the AWS CLI)"
  ok "AWS identity: $arn"

  local region vpcs vpc_q eips eip_q bpa
  for region in "$CL_A_REGION" "$CL_B_REGION"; do
    vpcs=$(aws ec2 describe-vpcs --region "$region" --query 'length(Vpcs)' --output text)
    vpc_q=$(aws service-quotas get-service-quota --region "$region" --service-code vpc \
      --quota-code L-F678F1CE --query Quota.Value --output text 2>/dev/null || echo 5)
    eips=$(aws ec2 describe-addresses --region "$region" --query 'length(Addresses)' --output text)
    eip_q=$(aws service-quotas get-service-quota --region "$region" --service-code ec2 \
      --quota-code L-0263D0A3 --query Quota.Value --output text 2>/dev/null || echo 5)
    # eksctl creates one VPC and one NAT gateway (one Elastic IP) per cluster.
    if aws eks describe-cluster --name "$( [[ $region == "$CL_A_REGION" ]] && echo "$CL_A_NAME" || echo "$CL_B_NAME")" \
         --region "$region" >/dev/null 2>&1; then
      ok "[$region] cluster already exists (quota check skipped)"
    else
      if (( vpcs < ${vpc_q%.*} )); then ok "[$region] VPCs $vpcs/${vpc_q%.*}"
      else warn "[$region] VPC quota full ($vpcs/${vpc_q%.*})"; fail=1; fi
      if (( eips < ${eip_q%.*} )); then ok "[$region] Elastic IPs $eips/${eip_q%.*}"
      else warn "[$region] Elastic IP quota full ($eips/${eip_q%.*})"; fail=1; fi
    fi
    bpa=$(aws ec2 describe-vpc-block-public-access-options --region "$region" \
      --query VpcBlockPublicAccessOptions.InternetGatewayBlockMode --output text 2>/dev/null || echo unknown)
    if [[ "$bpa" == off || "$bpa" == unknown ]]; then
      ok "[$region] VPC Block Public Access: $bpa"
    else
      warn "[$region] VPC Block Public Access is '$bpa': the NAT gateway and the internet-facing load balancers need an exclusion on the public subnets (README, Troubleshooting)"
    fi
  done
  ((fail == 0)) || die "free the quota above or request an increase before ./fedmesh up"
  ok "preflight passed"
}

# --- up ----------------------------------------------------------------------------
create_cluster() {
  side_vars "$1"
  if aws eks describe-cluster --name "$NAME" --region "$REGION" >/dev/null 2>&1; then
    echo "cluster $NAME already exists"; return
  fi
  eksctl create cluster -f "$HERE/clusters/$CTX.yaml"
}

cmd_up() {
  phase "Clusters (eksctl, both Regions in parallel, ~18 min)"
  log "logs: $LOG_DIR/create_cluster-{$CL_A_CTX,$CL_B_CTX}.log"
  both_parallel create_cluster || die "cluster creation failed"
  ok "both clusters are ACTIVE"
  cmd_kubeconfig
}

cmd_kubeconfig() {
  phase "kubectl contexts"
  aws eks update-kubeconfig --name "$CL_A_NAME" --region "$CL_A_REGION" --alias "$CL_A_CTX"
  aws eks update-kubeconfig --name "$CL_B_NAME" --region "$CL_B_REGION" --alias "$CL_B_CTX"
  ok "contexts $CL_A_CTX and $CL_B_CTX"
}

# --- restrict ------------------------------------------------------------------------
# Each cluster keeps the PRIVATE endpoint on (its own nodes reach the API inside
# the VPC) and limits the PUBLIC endpoint to your workstation and the peer
# cluster's NAT egress IPs (the peer's rotator mints tokens through it).
# Override the workstation CIDR(s) with ADMIN_CIDRS="198.51.100.7/32,...".
restrict_one() {
  side_vars "$1"
  local cidrs nats current id status
  nats=$(nat_ips "$PEER_NAME" "$PEER_REGION" | sed 's#$#/32#' | paste -sd, -)
  [[ -n "$nats" ]] || die "no NAT IPs found for $PEER_NAME; refusing to restrict (the peer rotator would lose access)"
  cidrs=$(echo "$ADMIN_CIDRS,$nats" | tr -d '[:space:]')
  # shellcheck disable=SC2016 # backticks are a JMESPath literal
  current=$(aws eks describe-cluster --name "$NAME" --region "$REGION" \
    --query 'cluster.resourcesVpcConfig.[endpointPrivateAccess, join(`,`, sort(publicAccessCidrs))]' --output text)
  if [[ "$current" == "True"$'\t'"$(echo "$cidrs" | tr ',' '\n' | sort | paste -sd, -)" ]]; then
    echo "[$NAME] already restricted to $cidrs"; return
  fi
  echo "[$NAME] private endpoint on, public endpoint limited to $cidrs"
  id=$(aws eks update-cluster-config --name "$NAME" --region "$REGION" \
    --resources-vpc-config "endpointPublicAccess=true,endpointPrivateAccess=true,publicAccessCidrs=$cidrs" \
    --query update.id --output text)
  for _ in $(seq 1 60); do
    status=$(aws eks describe-update --name "$NAME" --region "$REGION" --update-id "$id" --query update.status --output text)
    case "$status" in
      Successful) echo "[$NAME] endpoint update done"; return ;;
      Failed|Cancelled) die "[$NAME] endpoint update $id: $status" ;;
    esac
    sleep 20
  done
  die "[$NAME] endpoint update $id still $status after 20 min"
}

cmd_restrict() {
  phase "Restrict the EKS API endpoints"
  ADMIN_CIDRS="${ADMIN_CIDRS:-$(my_cidr)}"
  export ADMIN_CIDRS
  both_parallel restrict_one || die "endpoint restriction failed"
  cat "$LOG_DIR/restrict_one-$CL_A_CTX.log" "$LOG_DIR/restrict_one-$CL_B_CTX.log"
  ok "public API endpoints restricted (run again if your public IP changes)"
}

# --- down --------------------------------------------------------------------------
lb_count() {
  local cluster="$1" region="$2" vpc
  vpc=$(aws eks describe-cluster --name "$cluster" --region "$region" --query cluster.resourcesVpcConfig.vpcId --output text)
  echo $(( $(aws elb describe-load-balancers --region "$region" --query "length(LoadBalancerDescriptions[?VPCId=='$vpc'])" --output text) \
         + $(aws elbv2 describe-load-balancers --region "$region" --query "length(LoadBalancers[?VpcId=='$vpc'])" --output text) ))
}

delete_cluster() {
  side_vars "$1"
  aws eks describe-cluster --name "$NAME" --region "$REGION" >/dev/null 2>&1 || { echo "$NAME not found"; return; }
  eksctl delete cluster --name "$NAME" --region "$REGION" --disable-nodegroup-eviction --wait
}

cmd_down() {
  phase "Teardown"
  if [[ "${1:-}" != "--yes" ]]; then
    echo "This DELETES $CL_A_NAME ($CL_A_REGION), $CL_B_NAME ($CL_B_REGION), their VPCs and the rotator IAM roles."
    read -r -p "Type DELETE to confirm: " ans
    [[ "$ans" == "DELETE" ]] || die "aborted"
  fi

  # 1. Release the load balancers first. Delete the Gateways (otherwise Istio
  #    recreates their Services) and every LoadBalancer Service, then wait until
  #    AWS shows no load balancer left in each cluster VPC. Leftover load
  #    balancers keep billing and block the VPC delete.
  local ctx cluster region pair n ns name
  for ctx in "$CL_A_CTX" "$CL_B_CTX"; do
    kubectl config get-contexts -o name 2>/dev/null | grep -qx "$ctx" || continue
    log "[$ctx] deleting Gateways and LoadBalancer Services"
    kubectl --context "$ctx" delete gateway --all -A --ignore-not-found --wait=true || true
    kubectl --context "$ctx" get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null |
      while read -r ns name; do kubectl --context "$ctx" -n "$ns" delete svc "$name" --wait=true; done
  done
  for pair in "$CL_A_NAME:$CL_A_REGION" "$CL_B_NAME:$CL_B_REGION"; do
    cluster="${pair%%:*}"; region="${pair##*:}"
    aws eks describe-cluster --name "$cluster" --region "$region" >/dev/null 2>&1 || continue
    for i in $(seq 1 40); do
      n=$(lb_count "$cluster" "$region"); [[ "$n" == 0 ]] && break
      log "[$cluster] waiting for $n load balancer(s) to be deleted ($i/40)"; sleep 15
    done
    [[ "$n" == 0 ]] || die "[$cluster] load balancers still present; delete them before retrying"
  done

  # 2. Delete both clusters in parallel.
  log "deleting clusters (logs: $LOG_DIR/delete_cluster-*.log)"
  both_parallel delete_cluster || die "an eksctl delete failed; check CloudFormation in both Regions"

  # 3. IAM roles created by the rotation step (no attached policies).
  local role
  for cluster in "$CL_A_NAME" "$CL_B_NAME"; do
    role="fedmesh-rotator-${cluster}"
    if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
      aws iam delete-role --role-name "$role" && ok "deleted IAM role $role"
    fi
  done

  # 4. Local material: demo CA keys under data/.
  if [[ "${1:-}" != "--yes" ]]; then
    read -r -p "Also delete local data/ (demo CA private keys)? [y/N] " wipe
    [[ "$wipe" == "y" ]] && rm -rf "$HERE/data" && ok "deleted $HERE/data"
  fi
  ok "teardown complete. If you deployed Distributed Load Testing on AWS only for this demo, delete its stack too."
}
