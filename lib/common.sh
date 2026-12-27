# Shared configuration and helpers for ./fedmesh. Sourced, never executed.
# shellcheck shell=bash disable=SC2034,SC2153

# --- Configuration (override with environment variables) ---------------------
# Uses your standard AWS credential chain. Set AWS_PROFILE to pick a profile.
if [[ -n "${AWS_PROFILE:-}" ]]; then export AWS_PROFILE; fi

# Cluster A: primary Region (the load test targets its ingress).
# If you change a cluster name or Region, change clusters/*.yaml to match.
CL_A_NAME="${CL_A_NAME:-dlt-mesh-use1}"
CL_A_REGION="${CL_A_REGION:-us-east-1}"
CL_A_CTX="use1"
CL_A_NETWORK="network-use1"

# Cluster B: second Region.
CL_B_NAME="${CL_B_NAME:-dlt-mesh-sae1}"
CL_B_REGION="${CL_B_REGION:-sa-east-1}"
CL_B_CTX="sae1"
CL_B_NETWORK="network-sae1"

MESH_ID="dlt-mesh"  # must match meshID in manifests/istio-*.yaml

# Pinned Istio. Ambient multi-network multicluster is beta in Istio 1.31.
ISTIO_VERSION="${ISTIO_VERSION:-1.31.0}"
# Gateway API CRDs: the EXPERIMENTAL channel is required (HBONE listener and
# the istio-east-west GatewayClass). Install it once, never the standard one.
GWAPI_VERSION="${GWAPI_VERSION:-v1.2.1}"
GWAPI_MANIFEST="https://github.com/kubernetes-sigs/gateway-api/releases/download/$GWAPI_VERSION/experimental-install.yaml"
# SHA-256 of experimental-install.yaml for v1.2.1. Update it with the version.
GWAPI_SHA256="${GWAPI_SHA256:-d3aa6723a3306770cffb601ee22af3d35da43acfa1ca547fc0d3bce08dad66e7}"

# Demo workload: AWS retail-store-sample-app (pinned release). The `catalog`
# Service is marked global so the mesh fails it over across Regions.
RETAIL_VERSION="${RETAIL_VERSION:-v1.6.2}"
RETAIL_MANIFEST="${RETAIL_MANIFEST:-https://github.com/aws-containers/retail-store-sample-app/releases/download/$RETAIL_VERSION/kubernetes.yaml}"
# SHA-256 of kubernetes.yaml for v1.6.2. Update it with the version.
RETAIL_SHA256="${RETAIL_SHA256:-d686128c926e88d84463d17711262cc63175aa0222e69fd96572bda5526255c9}"
GLOBAL_SVC="${GLOBAL_SVC:-catalog}"

# Repo-relative paths
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERTS_DIR="$HERE/data/certs"
LOG_DIR="$HERE/data/logs"
MANIFESTS="$HERE/manifests"
mkdir -p "$HERE/data" "$LOG_DIR"

# --- Output --------------------------------------------------------------------
if [[ ( -t 1 || -n "${FEDMESH_COLOR:-}" ) && -z "${NO_COLOR:-}" ]]; then
  C_STEP=$'\033[1;36m' C_OK=$'\033[1;32m' C_WARN=$'\033[1;33m' C_ERR=$'\033[1;31m' C_DIM=$'\033[2m' C_OFF=$'\033[0m'
else
  C_STEP="" C_OK="" C_WARN="" C_ERR="" C_DIM="" C_OFF=""
fi
log()  { printf '%s>>> %s%s\n' "$C_STEP" "$*" "$C_OFF"; }
ok()   { printf '%s ok %s%s\n' "$C_OK" "$*" "$C_OFF"; }
warn() { printf '%swarn %s%s\n' "$C_WARN" "$*" "$C_OFF" >&2; }
die()  { printf '%serror %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }
phase() { printf '\n%s==== %s ====%s\n' "$C_STEP" "$*" "$C_OFF"; }

# Run "<fn> A" and "<fn> B" in parallel with one log file each; fail if either fails.
both_parallel() {
  local fn="$1" pa pb rc=0
  "$fn" A > "$LOG_DIR/$fn-$CL_A_CTX.log" 2>&1 & pa=$!
  "$fn" B > "$LOG_DIR/$fn-$CL_B_CTX.log" 2>&1 & pb=$!
  wait "$pa" || { rc=1; warn "$fn failed for $CL_A_NAME, see $LOG_DIR/$fn-$CL_A_CTX.log"; }
  wait "$pb" || { rc=1; warn "$fn failed for $CL_B_NAME, see $LOG_DIR/$fn-$CL_B_CTX.log"; }
  return $rc
}

# Cluster attributes by side (A or B): side_vars A -> sets NAME REGION CTX NET PEER_*
side_vars() {
  if [[ "$1" == A ]]; then
    NAME=$CL_A_NAME REGION=$CL_A_REGION CTX=$CL_A_CTX NET=$CL_A_NETWORK
    PEER_NAME=$CL_B_NAME PEER_REGION=$CL_B_REGION PEER_CTX=$CL_B_CTX
  else
    NAME=$CL_B_NAME REGION=$CL_B_REGION CTX=$CL_B_CTX NET=$CL_B_NETWORK
    PEER_NAME=$CL_A_NAME PEER_REGION=$CL_A_REGION PEER_CTX=$CL_A_CTX
  fi
}

# --- Preconditions -------------------------------------------------------------
require_tools() {
  local t missing=()
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  ((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (see README, Prerequisites)"
}

require_contexts() {
  local c
  for c in "$CL_A_CTX" "$CL_B_CTX"; do
    kubectl config get-contexts -o name 2>/dev/null | grep -qx "$c" ||
      die "kubectl context '$c' not found; run ./fedmesh up first"
  done
}

# --- Pinned downloads ------------------------------------------------------------
# Pinned Istio distribution, downloaded once and verified against the SHA-256
# published with the Istio 1.31.0 release.
ISTIO_HOME="${ISTIO_HOME:-$HERE/.istio/istio-$ISTIO_VERSION}"
ISTIOCTL="$ISTIO_HOME/bin/istioctl"
ensure_istio() {
  [[ -x "$ISTIO_HOME/bin/istioctl" ]] && return
  local os arch plat sum
  os=$(uname -s); arch=$(uname -m)
  case "$os/$arch" in
    Darwin/arm64)   plat=osx-arm64;   sum=263844544567c2137576a24c19c087a48f3b9b8188d76176efdd5eacc23f553c ;;
    Darwin/x86_64)  plat=osx;         sum=69652e0f2aeda35b3f7b8142426b53b39d6155a31cc82c31fced09ec82d583f8 ;;
    Linux/x86_64)   plat=linux-amd64; sum=79fda9a16d0e718677cd8a1c01eb859dc90e18adf7fcd2a7c18cfb8819ab4903 ;;
    Linux/aarch64|Linux/arm64) plat=linux-arm64; sum=1ebedd17ae4d49c56887d0d7c264486d6cf2d0e43d5fefcad78afdf922fee112 ;;
    *) die "unsupported platform $os/$arch" ;;
  esac
  [[ "$ISTIO_VERSION" == "1.31.0" ]] || die "checksums are pinned for Istio 1.31.0 only"
  local tgz="istio-$ISTIO_VERSION-$plat.tar.gz" dir; dir="$(dirname "$ISTIO_HOME")"
  log "Downloading $tgz"
  mkdir -p "$dir"
  curl -fsSL -o "$dir/$tgz" "https://github.com/istio/istio/releases/download/$ISTIO_VERSION/$tgz"
  echo "$sum  $dir/$tgz" | shasum -a 256 -c -
  tar -xzf "$dir/$tgz" -C "$dir" && rm -f "$dir/$tgz"
}

# Download a manifest once into .manifests/, verify its pinned SHA-256 and print
# the local path. Nothing is applied straight from a URL.
fetch_verified() {
  local url="$1" sum="$2" dir="$HERE/.manifests" f
  f="$dir/$(printf '%s' "$url" | shasum -a 256 | cut -c1-16)-$(basename "$url")"
  mkdir -p "$dir"
  if [[ ! -f "$f" ]]; then
    curl -fsSL -o "$f.tmp" "$url"
    mv "$f.tmp" "$f"
  fi
  echo "$sum  $f" | shasum -a 256 -c - >&2 || { rm -f "$f"; die "checksum mismatch for $url"; }
  echo "$f"
}

# --- Network helpers -----------------------------------------------------------
# Public IP of this workstation, as a /32 (used to restrict API and ingress).
my_cidr() { echo "$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')/32"; }

# NAT gateway egress IPs of a cluster's VPC, one per line.
nat_ips() {
  local cluster="$1" region="$2" vpc
  vpc=$(aws eks describe-cluster --name "$cluster" --region "$region" --query cluster.resourcesVpcConfig.vpcId --output text)
  aws ec2 describe-nat-gateways --region "$region" \
    --filter Name=vpc-id,Values="$vpc" Name=state,Values=available \
    --query 'NatGateways[].NatGatewayAddresses[].PublicIp' --output text | tr -s '\t ' '\n' | sed '/^$/d'
}
