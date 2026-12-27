# Load-testing a federated Istio ambient mesh across two AWS Regions

This project builds a **multi-Region, federated service mesh** on Amazon EKS
using **Istio in ambient mode** (sidecarless) and drives it with
**Distributed Load Testing on AWS (DLT)**.

The story it tells end to end:

1. Two EKS clusters — one in **us-east-1**, one in **sa-east-1** — each running
   Istio ambient (ztunnel + waypoints, no sidecars).
2. The two meshes are **federated** (multi-primary, multi-network) behind a
   shared root CA, so a Service marked global is one logical service spanning
   both Regions with **locality-aware routing and cross-Region failover**.
3. The workload is the **AWS retail-store-sample-app** (ui, catalog, carts,
   orders, checkout + in-cluster datastores). Its `catalog` service is marked
   global, so the storefront transparently uses the local catalog and fails
   over to the other Region's catalog when the local one drains.
4. DLT load-tests the storefront through each Region's ingress with three
   browsing profiles (home, catalog browse, shopper journey).
5. The k6 `kpi-*.csv` artifacts capture the mesh's behaviour under load —
   including the latency jump when the local catalog drains and traffic fails
   over to the other Region — ready to chart with any visualization tool.

> [!IMPORTANT]
> This is sample code for demonstration and learning purposes only. It is **not
> production-ready**: it uses public (allowlisted) cluster endpoints, an HTTP
> storefront without TLS, an offline demo root CA
> and in-cluster datastores. Review and harden it (security, availability,
> cost) against your own requirements before using any part of it in a
> production environment.

> Istio upstream lists ambient multi-network multicluster as **beta** in
> Istio 1.31. Expect a few rough edges (see *Known limitations*).

## Architecture

```
                         Distributed Load Testing on AWS (k6)
                                    │
                 ┌──────────────────┴──────────────────┐
                 ▼                                      ▼
        us-east-1 ingress LB                   sa-east-1 ingress LB 
                 │                                      │
     ┌───────────┴────────────┐            ┌────────────┴───────────┐
     │  EKS: dlt-mesh-use1     │  east-west │   EKS: dlt-mesh-sae1   │
     │  Istio ambient          │◀──mTLS───▶ │   Istio ambient        │
     │  network-use1           │  gateway   │   network-sae1         │
     │  retail-store: ui →     │            │  retail-store: ui →    │
     │   catalog(GLOBAL)/carts │            │   catalog(GLOBAL)/carts│
     │   /orders/checkout      │            │   /orders/checkout     │
     └─────────────────────────┘            └────────────────────────┘
                 └───────── shared root CA (mesh: dlt-mesh) ──────────┘
```

## Prerequisites

- AWS CLI v2 with credentials that can create Amazon EKS clusters, VPCs, load
  balancers and IAM roles in both Regions (set `AWS_PROFILE` to pick a profile).
- `eksctl`, `kubectl`, `make`, `openssl` and `curl`. The scripts download the
  pinned Istio 1.31.0 release into `.istio/` and verify its SHA-256 checksum.
- To run the load test: a deployed
  [Distributed Load Testing on AWS](https://aws.amazon.com/solutions/implementations/distributed-load-testing-on-aws/)
  stack in us-east-1. It runs the k6 script and writes the `kpi-*.csv` results
  to its S3 bucket.
- Optional, for the charts: Python 3.10+ and `pip install -r loadtest/requirements.txt`.

## Run it

```bash
# 1. Provision both clusters (~18 min each; run in parallel).
eksctl create cluster -f clusters/use1.yaml &
eksctl create cluster -f clusters/sae1.yaml &
wait

./scripts/00-kubeconfig.sh       # kubectl contexts: use1 / sae1
./scripts/00b-certs.sh           # offline demo root CA + one intermediate per cluster
./scripts/01-istio-install.sh    # Istio ambient + shared CA on both
./scripts/02-federate.sh         # east-west gateways + cross-cluster discovery
./scripts/02b-rotate-remote-secrets.sh  # short-lived, rotated remote-secret tokens
./scripts/02c-restrict-api-endpoints.sh # required: API only from your IP + peer NAT
./scripts/03-observability.sh    # Prometheus + Kiali on both
./scripts/04-deploy-app.sh       # retail store app, global catalog, ingress (your IP only), waypoint
./scripts/05-endpoints.sh        # print each Region's ingress hostname
```

Then create a k6 test in Distributed Load Testing on AWS with
`loadtest/mesh-targets.js`, set `TARGET_URL` to the us-east-1 ingress URL, and
use the traffic shape from the measurements below (3 tasks, concurrency 10,
1 min ramp-up, 3 min hold).

The storefront load balancers only accept your workstation's IP by default.
Before the load test, allow the load generator's egress IPs too and re-run
`04-deploy-app.sh` (it is idempotent), for example when the DLT tasks leave
through a NAT gateway:

```bash
INGRESS_ALLOWED_CIDRS="$(curl -s https://checkip.amazonaws.com)/32,<DLT NAT IP>/32" \
  ./scripts/04-deploy-app.sh
```

## Visualizing the results (optional)

DLT stores each run's k6 `kpi-*.csv` files in its results S3 bucket. Download
them to `data/dlt-results/` and chart the catalog latency and the throughput
around the drain window:

```bash
python3 loadtest/plot_failover.py --csv 'data/dlt-results/kpi-*.csv' \
  --drain-start '2026-09-18 17:12:26' --drain-end '2026-09-18 17:13:54'
```

## Failover demo

With load running against the us-east-1 ingress, drain the local catalog:

```bash
kubectl --context use1 -n demo scale deploy/catalog --replicas=0
```

The storefront keeps serving: `ui` calls to the global `catalog` service go
through the `demo-waypoint` proxy, which sends them across the east-west gateway
to sa-east-1 while no local endpoint is left. In us-east-1,
`istioctl ztunnel-config services` only counts the local endpoints, so it shows
`catalog` dropping from 1/1 to 0/0 while requests keep succeeding; the remote
endpoint is visible from the sa-east-1 side:

```bash
istioctl --context use1 ztunnel-config services | grep "demo  *catalog "   # 1/1 -> 0/0 during the drain
istioctl --context sae1 ztunnel-config services | grep "demo  *catalog "   # 2/2 (local + remote)
kubectl --context sae1 -n demo logs deploy/catalog --since=1m | grep -c " 200 "  # requests served cross-Region
```

A direct `/health` probe confirms the hop: it answers **200** the whole time,
stepping from ~16 ms (local pod) to ~119 ms (cross-Region RTT us-east-1↔sa-east-1).
Scale it back with `--replicas=1` and the endpoint count returns to 2/2.
Expect one or two failed requests while the restored pod joins (retested on
18/12/2026: 1 of 20 requests returned 500 during the restore, then all 200).

**Measured under load (Distributed Load Testing on AWS, k6, us-east-1 ingress, 30 virtual users).** Draining
the local catalog mid-run, the storefront stayed up and the `catalog`
response-time series stepped up cleanly instead of erroring:

| Metric | Local (steady) | During cross-Region failover |
|---|---|---|
| `catalog` p50 | 301 ms | 803 ms |
| `catalog` p95 | 740 ms | 1928 ms |

Whole run: 3,673 requests succeeded and 2 failed (0.05 %).
Retested on 25/12/2026 on freshly created clusters, following this README end to
end: 3,327 requests succeeded and 3 failed (0.09 %, all HTTP 500 on `catalog`
around the drain and restore).

Before the ambient multi-network fixes (see *Known limitations*), the same drain
produced **820 HTTP 5xx** on `ui → catalog` because the remote endpoint was never
discovered — the storefront hard-failed instead of failing over. The three fixes
that made cross-Region failover work are encoded in `manifests/istio-*.yaml` and
`scripts/02-federate.sh`:

1. istiod `AMBIENT_ENABLE_MULTI_NETWORK=true` and `AMBIENT_ENABLE_BAGGAGE=true`.
2. An **ambient** east-west gateway on the HBONE port (15008) via Gateway API
   (`gatewayClassName: istio-east-west`) — not the sidecar 15443 gateway.
3. Gateway API **EXPERIMENTAL**-channel CRDs (v1.2.1).

## Security model

- **No long-lived cross-cluster credential.** Each istiod reads its peer through a
  remote secret whose token lives 12 h. `02-federate.sh` streams the bootstrap
  secret to `kubectl apply` through stdin, so the token is never written to disk. A CronJob in each cluster
  (`scripts/02b-rotate-remote-secrets.sh`) mints a new one every 3 h.
- **The rotator's IAM role has no IAM permissions.** EKS Pod Identity gives the
  CronJob the role; `aws eks get-token` only presigns `sts:GetCallerIdentity`.
  An EKS access entry on the peer maps the role to the group
  `fedmesh:token-minter`, whose only RBAC is `create` on
  `serviceaccounts/token` for `istio-reader-service-account` in `istio-system`.
  Locally, the rotator can only `get`/`patch` the one remote secret.
- **Revocation.** Recreating `istio-reader-service-account` invalidates every
  token minted for it (verified: the old tokens return 401).
- **EKS API endpoints are restricted.** Private endpoint on for the nodes; the
  public endpoint only accepts your IP and the peer's NAT IPs (see
  [EKS API endpoints](#eks-api-endpoints)).
- **East-west gateways are restricted** to the peer cluster's NAT egress IPs
  (`loadBalancerSourceRanges`, applied through the Gateway `parametersRef`).
  Port 15008 only accepts mesh mTLS (`ISTIO_MUTUAL`).
- **What a leaked reader token can do.** The token belongs to
  `istio-reader-service-account`, whose Istio ClusterRole can `get`, `list`
  and `watch` Secrets, Pods, Services and other objects in **every namespace**
  of the peer cluster. The 12 h lifetime and revocation limit the exposure, but
  do not run this federation between clusters with different trust levels.
- **Lab CA.** `scripts/00b-certs.sh` creates an offline demo root that signs one
  intermediate per cluster (`data/certs`, gitignored). Only the intermediates
  are uploaded (`cacerts` Secret); keep `root-key.pem` off the clusters. For
  production, keep the root offline or in AWS Private Certificate Authority and
  issue the per-cluster intermediates from it.
- **Ingress.** The storefront Gateway is an internet-facing HTTP load balancer on
  port 80 (demo only, no TLS) that only accepts `INGRESS_ALLOWED_CIDRS`
  (default: your IP), applied through the Gateway `parametersRef` before the
  load balancer exists. The upstream `ui` Service is switched to `ClusterIP`, so
  the Gateway is the only entry point. Add TLS before exposing anything real.
- **Control plane logs.** `clusters/*.yaml` turns on the `audit` and
  `authenticator` logs, and node volumes are encrypted.
- **Supply chain.** Istio, the Gateway API CRDs and the retail-store manifest
  are downloaded from their GitHub releases and checked against pinned SHA-256
  values before anything is applied; the chart helper's Python dependencies are
  pinned. The rotator image is pinned by digest; it is a
  community image, so build and scan your own for anything beyond a demo.

### EKS API endpoints

Each cluster is created with both the private and the public API endpoint
(`clusterEndpoints` in `clusters/*.yaml`). Its own nodes use the private
endpoint inside the VPC. The public endpoint is needed because each rotator
calls the peer API through its NAT gateway; `scripts/02c-restrict-api-endpoints.sh`
(a required step) limits it to your IP and the peer's NAT IPs. If your public
IP changes, run the script again, or pass `ADMIN_CIDRS="<cidr>,<cidr>"`.

## Cost & teardown

Left running, the lab costs about **US$28 per day** at on-demand list prices
(December 2026). Check your own estimate with the
[AWS Pricing Calculator](https://calculator.aws/):

| Per day | us-east-1 | sa-east-1 |
|---|---|---|
| Amazon EKS control plane | US$2.40 | US$2.40 |
| 3 × `t3.large` nodes | US$5.99 | US$9.68 |
| NAT gateway (hourly charge) | US$1.08 | US$2.23 |
| 2 Classic Load Balancers (ingress, east-west) | US$1.20 | US$1.63 |
| 3 × 40 GB gp3 volumes | US$0.32 | US$0.61 |

Data transfer between the Regions, NAT data processing, CloudWatch Logs and
the Distributed Load Testing on AWS stack are extra.

Tear everything down with:

```bash
./scripts/99-teardown.sh    # asks for confirmation
```

It deletes the Gateways and LoadBalancer Services and waits until their load
balancers are gone. Then it deletes both clusters (VPCs, NAT gateways, node
groups) and the rotator IAM roles, and offers to delete the local `data/`
folder (demo CA keys). If you deployed Distributed Load Testing on AWS only for this demo,
delete its CloudFormation stack too.

## Known limitations (Istio 1.31 ambient multicluster)

- Multi-network only; single-network is untested/unsupported.
- Multi-primary only; primary-remote does not work.
- Waypoints must be **identically named** across clusters (here: `demo-waypoint`).
- Remote-network load is **not evenly balanced** (HTTP multiplexing) — a single
  remote endpoint can take a disproportionate share. This is expected.
- Ambient east-west gateways carry only meshed mTLS traffic.

## Third-party software

This repository contains only scripts and manifests. At run time it downloads
or deploys:

| Component | License | How it is used |
|---|---|---|
| [Istio](https://github.com/istio/istio) 1.31.0 (istioctl, sample addons, cert Makefile) | Apache-2.0 | Downloaded release, checksum-verified |
| [Kubernetes Gateway API](https://github.com/kubernetes-sigs/gateway-api) v1.2.1 CRDs | Apache-2.0 | Applied from the release URL |
| [AWS Retail Store Sample App](https://github.com/aws-containers/retail-store-sample-app) v1.6.2 | MIT-0 | Applied from the release URL |
| Prometheus and Kiali (Istio sample addons) | Apache-2.0 | Applied from the Istio release |
| [alpine/k8s](https://github.com/alpine-docker/k8s) image | MIT | Rotator CronJob, pinned by digest |
| pandas, matplotlib (optional charts) | BSD-3-Clause, PSF-based | `pip install -r loadtest/requirements.txt` |

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.
