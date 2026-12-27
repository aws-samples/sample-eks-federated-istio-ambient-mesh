# Mesh: shared trust, Istio ambient, federation, remote-secret rotation.
# shellcheck shell=bash disable=SC2034,SC2153

# --- trust -----------------------------------------------------------------------
# One offline demo root CA and one intermediate CA per cluster, signed by that
# root, from the certificate Makefile shipped with the pinned Istio release.
# Output goes to data/certs (gitignored); only the intermediates are uploaded
# (the `cacerts` Secret). For production, keep the root offline or in AWS
# Private Certificate Authority and issue the intermediates from it.
mesh_certs() {
  ensure_istio
  mkdir -p "$CERTS_DIR"
  local mk="$ISTIO_HOME/tools/certs/Makefile.selfsigned.mk" cluster
  (
    cd "$CERTS_DIR" || exit 1
    if [[ ! -f root-cert.pem ]]; then
      log "creating the offline demo root CA in $CERTS_DIR"
      make -f "$mk" root-ca
    else
      echo "root CA already present in $CERTS_DIR (reusing it)"
    fi
    for cluster in "$CL_A_NAME" "$CL_B_NAME"; do
      if [[ ! -f "$cluster/cert-chain.pem" ]]; then
        log "creating intermediate CA for $cluster"
        make -f "$mk" "$cluster-cacerts"
      fi
    done
    chmod 600 root-key.pem ./*/ca-key.pem
  )
  ok "certificates ready (keep data/certs/root-key.pem off the clusters)"
}

# --- Istio ambient ------------------------------------------------------------------
# Ambient profile on both clusters, each its own network, sharing one root CA.
istio_install_one() {
  side_vars "$1"
  [[ -f "$CERTS_DIR/$NAME/cert-chain.pem" ]] || die "missing $CERTS_DIR/$NAME (run the trust step first)"
  log "[$CTX] istio-system namespace, network label, shared CA secret"
  kubectl --context "$CTX" create namespace istio-system --dry-run=client -o yaml | kubectl --context "$CTX" apply -f -
  kubectl --context "$CTX" label namespace istio-system "topology.istio.io/network=$NET" --overwrite
  if ! kubectl --context "$CTX" -n istio-system get secret cacerts >/dev/null 2>&1; then
    kubectl --context "$CTX" -n istio-system create secret generic cacerts \
      --from-file="$CERTS_DIR/$NAME/ca-cert.pem" \
      --from-file="$CERTS_DIR/$NAME/ca-key.pem" \
      --from-file="$CERTS_DIR/$NAME/root-cert.pem" \
      --from-file="$CERTS_DIR/$NAME/cert-chain.pem"
  fi
  log "[$CTX] istioctl install (ambient, multi-network)"
  "$ISTIOCTL" install --context "$CTX" -f "$MANIFESTS/istio-$CTX.yaml" -y
  kubectl --context "$CTX" -n istio-system rollout status deploy/istiod --timeout=180s
}

mesh_istio() {
  ensure_istio
  istio_install_one A
  istio_install_one B
  ok "Istio ambient installed on both clusters"
}

# --- federation -------------------------------------------------------------------
# 1. An ambient east-west gateway per cluster for cross-network traffic.
# 2. A remote secret per cluster so each istiod discovers the peer's endpoints.
#
# EKS gotcha: `istioctl create-remote-secret` emits a kubeconfig that uses the
# `aws eks get-token` exec plugin, which istiod cannot run in-cluster. The
# remote secret is bootstrapped with a token-auth kubeconfig (BOOTSTRAP_TTL,
# default 12h); the rotation step then keeps it fresh with short-lived tokens.
#
# Ambient carries cross-network traffic over HBONE (double-HBONE) on port 15008
# through a Gateway API resource of class `istio-east-west`, NOT the sidecar-era
# SNI-15443 gateway. Two prerequisites the sidecar path does not need:
#   (a) the Gateway API EXPERIMENTAL channel CRDs;
#   (b) istiod with AMBIENT_ENABLE_MULTI_NETWORK=true (manifests/istio-*.yaml).
#
# Each east-west load balancer accepts traffic only from the peer cluster's NAT
# egress IPs (set before the load balancer exists, through parametersRef), and
# the step stops instead of leaving it open when it cannot find them.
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
# nat_ips() is defined in lib/common.sh.
ew_gateway() {
  local ctx="$1" net="$2" peer_cluster="$3" peer_region="$4" ranges="" ip
  for ip in $(nat_ips "$peer_cluster" "$peer_region"); do ranges+="      - ${ip}/32"$'\n'; done
  [[ -n "$ranges" ]] || { echo "[$ctx] no NAT IPs found for $peer_cluster; refusing to create an open east-west gateway" >&2; exit 1; }
  # shellcheck disable=SC2086  # word splitting flattens the range list onto one line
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

mesh_federate() {
  install_gwapi_experimental "$CL_A_CTX"
  install_gwapi_experimental "$CL_B_CTX"
  ew_gateway "$CL_A_CTX" "$CL_A_NETWORK" "$CL_B_NAME" "$CL_B_REGION"
  ew_gateway "$CL_B_CTX" "$CL_B_NETWORK" "$CL_A_NAME" "$CL_A_REGION"

  # --- 2. Cross-cluster endpoint discovery (EKS-safe remote secrets) ------------
  # Bootstrap token for istio-reader-service-account (rotated by mesh_rotation).
  remote_secret "$CL_A_CTX" "$CL_A_NAME" "$CL_B_CTX" "$CL_A_REGION" "$CL_A_NAME"
  remote_secret "$CL_B_CTX" "$CL_B_NAME" "$CL_A_CTX" "$CL_B_REGION" "$CL_B_NAME"
  ok "federation applied (check: ./fedmesh status)"
}

# --- remote-secret rotation ---------------------------------------------------------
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
# No long-lived credential anywhere; a leaked token expires in TOKEN_TTL and can
# only read what istio-reader-service-account reads. That is still a lot: the
# Istio reader ClusterRole can get/list/watch Secrets in every namespace of the
# peer cluster (see README, Security model).
TOKEN_TTL="${TOKEN_TTL:-12h}"
SCHEDULE="${SCHEDULE:-0 */3 * * *}"   # every 3 h: 4 refreshes inside one TTL
# Community image (kubectl + AWS CLI), pinned by digest. Replace it with an
# image you build and scan yourself for anything beyond a demo.
IMAGE="${ROTATOR_IMAGE:-alpine/k8s:1.33.13@sha256:e521cee1f1cb8699bc6e906b4ce6fe50e84addae97f52d5dcf05d3974002ac26}"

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


mesh_rotation() {
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
  setup_pair "$CL_A_CTX" "$CL_A_NAME" "$CL_A_REGION" "$CL_B_CTX" "$CL_B_NAME" "$CL_B_REGION"
  setup_pair "$CL_B_CTX" "$CL_B_NAME" "$CL_B_REGION" "$CL_A_CTX" "$CL_A_NAME" "$CL_A_REGION"

  # Rotate once now in both clusters and fail loudly if it does not work.
  local ctx job
  for ctx in "$CL_A_CTX" "$CL_B_CTX"; do
    job="rotate-now-$(date +%s)"
    log "[$ctx] first rotation ($job)"
    kubectl --context "$ctx" -n istio-system create job --from=cronjob/remote-secret-rotator "$job"
    kubectl --context "$ctx" -n istio-system wait --for=condition=complete "job/$job" --timeout=180s
  done
  ok "remote secrets now rotate every 3 h (token TTL $TOKEN_TTL)"
}

cmd_mesh() {
  require_contexts
  phase "Mesh 1/5: shared trust (offline demo root CA)"; mesh_certs
  phase "Mesh 2/5: Istio ambient on both clusters";      mesh_istio
  phase "Mesh 3/5: federation (east-west gateways, remote secrets)"; mesh_federate
  phase "Mesh 4/5: short-lived, rotated remote secrets";  mesh_rotation
  phase "Mesh 5/5: restrict the public EKS API endpoints"; cmd_restrict
}
