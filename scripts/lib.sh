#!/usr/bin/env bash
# Shared config for the federated ambient mesh demo scripts.
# Source this from every step: `source "$(dirname "$0")/lib.sh"`
set -euo pipefail

# --- Environment (override via env vars) -------------------------------------
# Uses your standard AWS credential chain. Set AWS_PROFILE to pick a profile.
if [[ -n "${AWS_PROFILE:-}" ]]; then export AWS_PROFILE; fi

# Cluster A (primary region, where the DLT stack lives)
# If you change a cluster name or Region, change clusters/*.yaml to match.
CL_A_NAME="${CL_A_NAME:-dlt-mesh-use1}"
CL_A_REGION="${CL_A_REGION:-us-east-1}"
CL_A_CTX="use1"
CL_A_NETWORK="network-use1"

# Cluster B (second region)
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

# Demo workload: AWS retail-store-sample-app (pinned release). The plain
# Kubernetes manifest deploys ui/catalog/carts/orders/checkout plus their
# in-cluster datastores; the `catalog` Service is marked global so the mesh
# fails it over cross-region.
RETAIL_VERSION="${RETAIL_VERSION:-v1.6.2}"
RETAIL_MANIFEST="${RETAIL_MANIFEST:-https://github.com/aws-containers/retail-store-sample-app/releases/download/$RETAIL_VERSION/kubernetes.yaml}"
# SHA-256 of kubernetes.yaml for v1.6.2. Update it with the version.
RETAIL_SHA256="${RETAIL_SHA256:-d686128c926e88d84463d17711262cc63175aa0222e69fd96572bda5526255c9}"
# Service marked global (single logical service spanning both regions).
GLOBAL_SVC="${GLOBAL_SVC:-catalog}"

# Repo-relative paths
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERTS_DIR="$HERE/data/certs"
MANIFESTS="$HERE/manifests"

mkdir -p "$HERE/data"

# Pinned Istio distribution, downloaded once and verified against the SHA-256
# published with the Istio 1.31.0 release.
ISTIO_HOME="${ISTIO_HOME:-$HERE/.istio/istio-$ISTIO_VERSION}"
ensure_istio() {
  [[ -x "$ISTIO_HOME/bin/istioctl" ]] && return
  local os arch plat sum
  os=$(uname -s); arch=$(uname -m)
  case "$os/$arch" in
    Darwin/arm64)   plat=osx-arm64;   sum=263844544567c2137576a24c19c087a48f3b9b8188d76176efdd5eacc23f553c ;;
    Darwin/x86_64)  plat=osx;         sum=69652e0f2aeda35b3f7b8142426b53b39d6155a31cc82c31fced09ec82d583f8 ;;
    Linux/x86_64)   plat=linux-amd64; sum=79fda9a16d0e718677cd8a1c01eb859dc90e18adf7fcd2a7c18cfb8819ab4903 ;;
    Linux/aarch64|Linux/arm64) plat=linux-arm64; sum=1ebedd17ae4d49c56887d0d7c264486d6cf2d0e43d5fefcad78afdf922fee112 ;;
    *) echo "Unsupported platform $os/$arch" >&2; exit 1 ;;
  esac
  [[ "$ISTIO_VERSION" == "1.31.0" ]] || { echo "Checksums are pinned for Istio 1.31.0 only" >&2; exit 1; }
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
  echo "$sum  $f" | shasum -a 256 -c - >&2 || { rm -f "$f"; echo "Checksum mismatch for $url" >&2; exit 1; }
  echo "$f"
}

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

log() { printf '\n\033[1;36m>>> %s\033[0m\n' "$*"; }
