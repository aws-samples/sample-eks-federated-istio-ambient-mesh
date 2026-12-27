#!/usr/bin/env bash
# Create the shared trust for the two meshes: one offline demo root CA and one
# intermediate CA per cluster, signed by that root. Uses the certificate
# Makefile shipped with the pinned Istio release. Output goes to data/certs
# (gitignored):
#   data/certs/root-cert.pem, root-key.pem            offline root (never uploaded)
#   data/certs/<cluster>/{ca-cert,ca-key,root-cert,cert-chain}.pem
# 01-istio-install.sh loads each cluster's intermediate as the `cacerts`
# Secret. For production, keep the root offline or in AWS Private Certificate
# Authority and issue the intermediates from it.
source "$(dirname "$0")/lib.sh"
ensure_istio

mkdir -p "$CERTS_DIR"
cd "$CERTS_DIR" || exit 1
MK="$ISTIO_HOME/tools/certs/Makefile.selfsigned.mk"
if [[ ! -f root-cert.pem ]]; then
  log "Creating the offline demo root CA in $CERTS_DIR"
  make -f "$MK" root-ca
else
  log "Root CA already present in $CERTS_DIR (reusing it)"
fi
for cluster in "$CL_A_NAME" "$CL_B_NAME"; do
  if [[ ! -f "$cluster/cert-chain.pem" ]]; then
    log "Creating intermediate CA for $cluster"
    make -f "$MK" "$cluster-cacerts"
  fi
done
chmod 600 root-key.pem ./*/ca-key.pem
log "Certificates ready. Keep data/certs/root-key.pem out of the clusters."
