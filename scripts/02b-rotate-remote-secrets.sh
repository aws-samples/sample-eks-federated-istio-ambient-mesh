#!/usr/bin/env bash
# Short-lived, automatically rotated remote secrets. 02-federate.sh bootstraps
# each remote secret with a 12 h token; this step keeps it fresh.
#
# Each cluster runs a CronJob in istio-system that refreshes the remote secret
# it CONSUMES (the one that points at its peer):
#   1. EKS Pod Identity gives the CronJob an IAM role. The role has no IAM
#      permissions at all: `aws eks get-token` only presigns sts:GetCallerIdentity.
#   2. An EKS access entry on the PEER cluster maps that role to the Kubernetes
#      group `fedmesh:token-minter`. The only RBAC bound to that group is
#      `create serviceaccounts/token` on istio-reader-service-account in
#      istio-system: it cannot read Secrets, Pods or anything else.
#   3. The CronJob mints a TOKEN_TTL reader token in the peer, wraps it as the
#      Istio remote secret, and updates the local Secret (local RBAC: get/patch
#      on that one Secret name). istiod watches the Secret and reloads it.
#
# Net effect: no long-lived credential anywhere; a leaked token expires in
# TOKEN_TTL and can only read what istio-reader-service-account reads. That
# is still a lot: the Istio reader ClusterRole can get/list/watch Secrets in
# every namespace of the peer cluster (see README, Security model).
source "$(dirname "$0")/lib.sh"

TOKEN_TTL="${TOKEN_TTL:-12h}"
SCHEDULE="${SCHEDULE:-0 */3 * * *}"   # every 3 h: 4 refreshes inside one TTL
# Community image (kubectl + AWS CLI), pinned by digest. Replace it with an
# image you build and scan yourself for anything beyond a demo.
IMAGE="${ROTATOR_IMAGE:-alpine/k8s:1.33.13@sha256:e521cee1f1cb8699bc6e906b4ce6fe50e84addae97f52d5dcf05d3974002ac26}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

ensure_pod_identity_agent() {
  local cluster="$1" region="$2"
  if ! aws eks describe-addon --cluster-name "$cluster" --region "$region" \
       --addon-name eks-pod-identity-agent >/dev/null 2>&1; then
    log "[$cluster] install eks-pod-identity-agent add-on"
    aws eks create-addon --cluster-name "$cluster" --region "$region" \
      --addon-name eks-pod-identity-agent >/dev/null
  fi
  aws eks wait addon-active --cluster-name "$cluster" --region "$region" \
    --addon-name eks-pod-identity-agent
}

# IAM role used by the rotator in cluster $1 (trust: EKS Pod Identity only).
ensure_role() {
  local role="$1" cluster="$2"
  if ! aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "IAM role $role (no permissions; trust pods.eks.amazonaws.com)"
    aws iam create-role --role-name "$role" \
      --description "Federated mesh: mints Istio reader tokens in the peer EKS cluster" \
      --tags Key=demo,Value=true Key=project,Value=eks-federated-mesh \
      --assume-role-policy-document "{
        \"Version\": \"2012-10-17\",
        \"Statement\": [{
          \"Effect\": \"Allow\",
          \"Principal\": {\"Service\": \"pods.eks.amazonaws.com\"},
          \"Action\": [\"sts:AssumeRole\", \"sts:TagSession\"],
          \"Condition\": {\"StringEquals\": {
            \"aws:SourceAccount\": \"$ACCOUNT_ID\",
            \"aws:RequestTag/eks-cluster-name\": \"$cluster\",
            \"aws:RequestTag/kubernetes-namespace\": \"istio-system\",
            \"aws:RequestTag/kubernetes-service-account\": \"remote-secret-rotator\"
          }}
        }]
      }" >/dev/null
    aws iam wait role-exists --role-name "$role"
  fi
}

# Peer side: access entry + the single RBAC permission.
peer_grant() {
  local peer_ctx="$1" peer_cluster="$2" peer_region="$3" role_arn="$4"
  log "[$peer_ctx] access entry for $role_arn -> group fedmesh:token-minter"
  if ! aws eks describe-access-entry --cluster-name "$peer_cluster" --region "$peer_region" \
       --principal-arn "$role_arn" >/dev/null 2>&1; then
    # A role created seconds ago can still be "invalid principal" for EKS
    # (IAM eventual consistency): retry for up to 2 minutes.
    local i err
    for i in $(seq 1 12); do
      if err=$(aws eks create-access-entry --cluster-name "$peer_cluster" --region "$peer_region" \
          --principal-arn "$role_arn" --kubernetes-groups fedmesh:token-minter \
          --type STANDARD 2>&1 >/dev/null); then
        break
      fi
      [[ "$err" == *"invalid principal"* && $i -lt 12 ]] || { echo "$err" >&2; exit 1; }
      log "[$peer_ctx] IAM role not visible to EKS yet, retrying ($i/12)"
      sleep 10
    done
  fi
  kubectl --context "$peer_ctx" apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: fedmesh-reader-token-minter
  namespace: istio-system
rules:
- apiGroups: [""]
  resources: ["serviceaccounts/token"]
  resourceNames: ["istio-reader-service-account"]
  verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: fedmesh-reader-token-minter
  namespace: istio-system
subjects:
- kind: Group
  name: fedmesh:token-minter
  apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: fedmesh-reader-token-minter
  apiGroup: rbac.authorization.k8s.io
EOF
}

# Local side: SA, Pod Identity association, RBAC on one Secret, CronJob.
local_rotator() {
  local ctx="$1" cluster="$2" region="$3" role_arn="$4" peer_cluster="$5" peer_region="$6"
  local secret="istio-remote-secret-${peer_cluster}" server ca
  server=$(aws eks describe-cluster --name "$peer_cluster" --region "$peer_region" --query cluster.endpoint --output text)
  ca=$(aws eks describe-cluster --name "$peer_cluster" --region "$peer_region" --query cluster.certificateAuthority.data --output text)
  log "[$ctx] rotator CronJob for $secret (ttl=$TOKEN_TTL, schedule='$SCHEDULE')"
  kubectl --context "$ctx" -n istio-system create serviceaccount remote-secret-rotator \
    --dry-run=client -o yaml | kubectl --context "$ctx" apply -f -
  local assoc
  assoc=$(aws eks list-pod-identity-associations --cluster-name "$cluster" --region "$region" \
    --namespace istio-system --service-account remote-secret-rotator \
    --query 'associations[0].associationId' --output text)
  if [[ "$assoc" == "None" || -z "$assoc" ]]; then
    aws eks create-pod-identity-association --cluster-name "$cluster" --region "$region" \
      --namespace istio-system --service-account remote-secret-rotator \
      --role-arn "$role_arn" >/dev/null
  fi
  kubectl --context "$ctx" apply -f - <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: remote-secret-rotator
  namespace: istio-system
rules:
- apiGroups: [""]
  resources: ["secrets"]
  resourceNames: ["${secret}"]
  verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: remote-secret-rotator
  namespace: istio-system
subjects:
- kind: ServiceAccount
  name: remote-secret-rotator
  namespace: istio-system
roleRef:
  kind: Role
  name: remote-secret-rotator
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: remote-secret-rotator
  namespace: istio-system
spec:
  schedule: "${SCHEDULE}"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 3
      template:
        metadata:
          labels:
            app: remote-secret-rotator
            istio.io/dataplane-mode: none
        spec:
          serviceAccountName: remote-secret-rotator
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 65534
            seccompProfile: {type: RuntimeDefault}
          containers:
          - name: rotate
            image: ${IMAGE}
            env:
            - {name: PEER_CLUSTER, value: "${peer_cluster}"}
            - {name: PEER_REGION, value: "${peer_region}"}
            - {name: PEER_SERVER, value: "${server}"}
            - {name: PEER_CA, value: "${ca}"}
            - {name: SECRET, value: "${secret}"}
            - {name: TOKEN_TTL, value: "${TOKEN_TTL}"}
            - {name: HOME, value: /tmp}
            securityContext:
              allowPrivilegeEscalation: false
              readOnlyRootFilesystem: true
              capabilities: {drop: ["ALL"]}
            volumeMounts:
            - {name: tmp, mountPath: /tmp}
            command: ["/bin/sh", "-ec"]
            args:
            - |
              echo "\$PEER_CA" | base64 -d > /tmp/peer-ca.crt
              EKS_TOKEN=\$(aws eks get-token --cluster-name "\$PEER_CLUSTER" --region "\$PEER_REGION" \
                --query status.token --output text)
              READER=\$(kubectl --server "\$PEER_SERVER" --certificate-authority /tmp/peer-ca.crt \
                --token "\$EKS_TOKEN" -n istio-system \
                create token istio-reader-service-account --duration "\$TOKEN_TTL")
              KUBECONFIG_DOC=\$(printf 'apiVersion: v1\nkind: Config\nclusters:\n- name: %s\n  cluster:\n    server: %s\n    certificate-authority-data: %s\nusers:\n- name: %s\n  user:\n    token: %s\ncontexts:\n- name: %s\n  context:\n    cluster: %s\n    user: %s\ncurrent-context: %s\n' \
                "\$PEER_CLUSTER" "\$PEER_SERVER" "\$PEER_CA" "\$PEER_CLUSTER" "\$READER" \
                "\$PEER_CLUSTER" "\$PEER_CLUSTER" "\$PEER_CLUSTER" "\$PEER_CLUSTER")
              B64=\$(printf '%s' "\$KUBECONFIG_DOC" | base64 | tr -d '\n')
              kubectl -n istio-system patch secret "\$SECRET" --type merge \
                -p "{\"data\":{\"\$PEER_CLUSTER\":\"\$B64\"},\"metadata\":{\"annotations\":{\"fedmesh/rotated-at\":\"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}}"
              echo "rotated \$SECRET (ttl \$TOKEN_TTL)"
            resources:
              requests: {cpu: 50m, memory: 64Mi}
              limits: {memory: 256Mi}
          volumes:
          - {name: tmp, emptyDir: {}}
EOF
}

setup_pair() {
  local ctx="$1" cluster="$2" region="$3" peer_ctx="$4" peer_cluster="$5" peer_region="$6"
  local role="fedmesh-rotator-${cluster}"
  local role_arn="arn:aws:iam::${ACCOUNT_ID}:role/${role}"
  ensure_pod_identity_agent "$cluster" "$region"
  ensure_role "$role" "$cluster"
  peer_grant "$peer_ctx" "$peer_cluster" "$peer_region" "$role_arn"
  local_rotator "$ctx" "$cluster" "$region" "$role_arn" "$peer_cluster" "$peer_region"
}

setup_pair "$CL_A_CTX" "$CL_A_NAME" "$CL_A_REGION" "$CL_B_CTX" "$CL_B_NAME" "$CL_B_REGION"
setup_pair "$CL_B_CTX" "$CL_B_NAME" "$CL_B_REGION" "$CL_A_CTX" "$CL_A_NAME" "$CL_A_REGION"

# Rotate once now in both clusters and fail loudly if it does not work.
for ctx in "$CL_A_CTX" "$CL_B_CTX"; do
  job="rotate-now-$(date +%s)"
  log "[$ctx] first rotation ($job)"
  kubectl --context "$ctx" -n istio-system create job --from=cronjob/remote-secret-rotator "$job"
  kubectl --context "$ctx" -n istio-system wait --for=condition=complete "job/$job" --timeout=180s
done
log "Remote secrets now rotate every 3 h (token TTL $TOKEN_TTL)."
