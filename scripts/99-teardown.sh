#!/usr/bin/env bash
# Tear down ALL demo infrastructure in both Regions: the load balancers created
# by Kubernetes, the two EKS clusters (eksctl CloudFormation stacks, node
# groups, VPCs, NAT gateways) and the IAM roles created by 02b.
source "$(dirname "$0")/lib.sh"

echo "This will DELETE clusters $CL_A_NAME ($CL_A_REGION) and $CL_B_NAME ($CL_B_REGION)."
read -r -p "Type the word DELETE to confirm: " ans
[[ "$ans" == "DELETE" ]] || { echo "Aborted."; exit 1; }

# 1. Release the load balancers first. Delete the Gateways (otherwise Istio
#    recreates their Services) and every LoadBalancer Service, then wait until
#    AWS shows no load balancer left in each cluster VPC. Leftover load
#    balancers keep billing and block the VPC delete.
lb_count() {
  local cluster="$1" region="$2" vpc
  vpc=$(aws eks describe-cluster --name "$cluster" --region "$region" --query cluster.resourcesVpcConfig.vpcId --output text)
  echo $(( $(aws elb describe-load-balancers --region "$region" --query "length(LoadBalancerDescriptions[?VPCId=='$vpc'])" --output text) \
         + $(aws elbv2 describe-load-balancers --region "$region" --query "length(LoadBalancers[?VpcId=='$vpc'])" --output text) ))
}
for ctx in "$CL_A_CTX" "$CL_B_CTX"; do
  log "[$ctx] deleting Gateways and LoadBalancer Services"
  kubectl --context "$ctx" delete gateway --all -A --ignore-not-found --wait=true
  kubectl --context "$ctx" get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' |
    while read -r ns name; do kubectl --context "$ctx" -n "$ns" delete svc "$name" --wait=true; done
done
for pair in "$CL_A_NAME:$CL_A_REGION" "$CL_B_NAME:$CL_B_REGION"; do
  cluster="${pair%%:*}"; region="${pair##*:}"
  for i in $(seq 1 40); do
    n=$(lb_count "$cluster" "$region"); [[ "$n" == 0 ]] && break
    log "[$cluster] waiting for $n load balancer(s) to be deleted ($i/40)"; sleep 15
  done
  [[ "$n" == 0 ]] || { echo "[$cluster] load balancers still present; delete them before retrying" >&2; exit 1; }
done

# 2. Delete both clusters in parallel and fail if either delete fails.
log "Deleting clusters $CL_A_NAME and $CL_B_NAME"
eksctl delete cluster --name "$CL_A_NAME" --region "$CL_A_REGION" --disable-nodegroup-eviction --wait & pid_a=$!
eksctl delete cluster --name "$CL_B_NAME" --region "$CL_B_REGION" --disable-nodegroup-eviction --wait & pid_b=$!
rc=0; wait "$pid_a" || rc=1; wait "$pid_b" || rc=1
[[ $rc == 0 ]] || { echo "An eksctl delete failed; check CloudFormation in both Regions" >&2; exit 1; }

# 3. IAM roles created by 02b-rotate-remote-secrets.sh (no attached policies).
for cluster in "$CL_A_NAME" "$CL_B_NAME"; do
  role="fedmesh-rotator-${cluster}"
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    aws iam delete-role --role-name "$role" && log "Deleted IAM role $role"
  fi
done

# 4. Local material: demo CA keys under data/.
read -r -p "Also delete local data/ (demo CA private keys)? [y/N] " wipe
[[ "$wipe" == "y" ]] && rm -rf "$HERE/data" && log "Deleted $HERE/data"
log "Teardown complete. If you deployed Distributed Load Testing on AWS for this demo, delete its CloudFormation stack too."
