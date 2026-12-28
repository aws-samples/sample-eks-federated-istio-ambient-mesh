# Cross-Region failover with a federated Istio ambient mesh on Amazon EKS

Two Amazon EKS clusters, one in **us-east-1** and one in **sa-east-1**, run
**Istio in ambient mode** (no sidecars) and are federated into one mesh
(multi-primary, multi-network). The demo app's `catalog` Service is marked
global, so when the local `catalog` goes away, the storefront keeps working by
calling the copy in the other Region. **Distributed Load Testing on AWS**
measures what users see while that happens.

One command, `./fedmesh`, builds, checks, drills and deletes the whole lab. A
terminal UI drives the same commands. Its stack panel shows every component
(EKS, istiod, ztunnel, waypoint, east-west gateway, Gateway API, Kiali,
Prometheus, app, ingress, token rotator, control plane logs) with its version
and a health dot per cluster.

![fedmesh TUI dashboard with the running stack](docs/tui-dashboard.png)

![fedmesh TUI during a failover drill](docs/tui-failover.png)

> [!IMPORTANT]
> This is sample code for demonstration and learning. It is **not
> production-ready**: it uses allowlisted public EKS endpoints, an HTTP
> storefront without TLS, an offline demo root CA and in-cluster datastores.
> Review and harden it for your own security, availability and cost
> requirements before you reuse any part of it.
>
> Istio lists ambient multi-network multicluster as **beta** in Istio 1.31.
> See [Known limitations](#known-limitations).

## Contents

- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Commands](#commands)
- [Failover drill](#failover-drill)
- [Load test with Distributed Load Testing on AWS](#load-test-with-distributed-load-testing-on-aws)
- [Security model](#security-model)
- [Cost and cleanup](#cost-and-cleanup)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)
- [Repository layout](#repository-layout)
- [Third-party software and trademarks](#third-party-software-and-trademarks)

## Architecture

![Architecture: two EKS clusters federated through HBONE east-west gateways](docs/architecture.png)

Open [`docs/architecture.html`](docs/architecture.html) in a browser for the
interactive version with a step-by-step walkthrough.

| Path | What happens |
|---|---|
| **Request** | The ingress load balancer sends traffic to `ui`. `ui` calls `catalog` through the ambient waypoint `demo-waypoint`. |
| **Global service** | `catalog` has the label `istio.io/global=true`, so its endpoints in both clusters form one Service. The waypoint sends each call to a local or a remote endpoint. |
| **Cross-Region hop** | A remote call leaves through HBONE (port 15008, mesh mTLS) to the peer's east-west gateway (`gatewayClassName: istio-east-west`). |
| **Discovery** | Each istiod watches the peer EKS API through a remote secret that holds a 12-hour token. |
| **Rotation** | A CronJob in each cluster mints a new token every 3 hours, using an IAM role that has no IAM permissions (see [Security model](#security-model)). |
| **Trust** | One offline demo root CA signs an intermediate for each cluster, so workloads in both clusters trust each other. |

Three settings make ambient cross-network failover work. They are in
`manifests/istio-*.yaml` and `lib/mesh.sh`:

1. istiod `AMBIENT_ENABLE_MULTI_NETWORK=true` and `AMBIENT_ENABLE_BAGGAGE=true`.
2. An **ambient** east-west gateway on HBONE port 15008 through Gateway API.
   The sidecar-style gateway on port 15443 does not work.
3. Gateway API CRDs from the **experimental** channel (v1.2.1).

Without them, draining the local `catalog` produced 820 HTTP 5xx errors
because the remote endpoint was never discovered.

## Prerequisites

- An AWS account where you can create EKS clusters, VPCs, NAT gateways, load
  balancers and IAM roles in us-east-1 and sa-east-1. Set `AWS_PROFILE` to
  choose the credentials.
- Room for **one VPC and one Elastic IP in each Region**. `./fedmesh preflight`
  checks this.
- `aws` (v2), `eksctl`, `kubectl`, `jq`, `curl`, `openssl` and `make`.
  `./fedmesh` downloads Istio 1.31.0 into `.istio/` and checks its SHA-256.
- For the TUI: Python 3.10 or later. `./fedmesh tui` creates `tui/.venv` the
  first time it runs.
- For the load test (optional): a
  [Distributed Load Testing on AWS](https://aws.amazon.com/solutions/implementations/distributed-load-testing-on-aws/)
  stack in us-east-1.

## Quick start

```bash
git clone https://github.com/aws-samples/sample-eks-federated-istio-ambient-mesh.git
cd sample-eks-federated-istio-ambient-mesh
export AWS_PROFILE=<your-profile>

./fedmesh tui          # terminal UI: press 1-4 in order, or use the keys below
# or, without the UI:
./fedmesh all          # preflight + up + mesh + app (about 30 minutes)
./fedmesh status       # health of both clusters and the storefront
./fedmesh failover     # drain the us-east-1 catalog for 60 s and watch it fail over
./fedmesh down         # delete everything (asks you to type DELETE)
```

TUI keys: `p` preflight, `u` create clusters, `m` mesh, `a` app, `f` failover
drill, `s` refresh status, `x` stop the running command, `d` tear down, `q`
quit. The TUI only runs `./fedmesh` commands and shows their output, so both
ways do the same thing.

## Commands

| Command | What it does | Time |
|---|---|---|
| `preflight` | Checks tools, credentials, VPC and Elastic IP quotas, and VPC Block Public Access mode in both Regions. | seconds |
| `up` | Creates both clusters in parallel from `clusters/*.yaml`, then writes the kubectl contexts `use1` and `sae1`. Skips clusters that already exist. | ~20 min |
| `mesh` | Demo CA and per-cluster intermediates, Istio ambient, east-west gateways, remote secrets, token rotation, and the EKS endpoint allowlist. | ~6 min |
| `app` | Prometheus and Kiali, the retail store app, the global `catalog`, the waypoint and the allowlisted ingress. Prints each Region's storefront URL. | ~4 min |
| `all` | `preflight`, `up`, `mesh` and `app` in order. | ~30 min |
| `status [--json]` | Nodes, API endpoint access, istiod, peer sync, east-west gateway, last rotation, `catalog` replicas and a storefront HTTP check, for both clusters. | ~15 s |
| `failover [--seconds N]` | The [failover drill](#failover-drill). | N + 50 s |
| `probe [SECONDS]` | Probes `ui → catalog` without draining anything. | |
| `endpoints` | Prints the storefront URL of each Region. | |
| `kiali [CTX] [PORT]` | Port-forwards Kiali (default `use1`, port 20001). | |
| `restrict` | Applies the EKS public endpoint allowlist again, for example after your IP changes. | ~3 min |
| `down [--yes]` | Deletes the Gateways and LoadBalancer Services, waits until the load balancers are gone, then deletes both clusters and the rotator IAM roles. | ~15 min |

Every step can run again safely. Logs of parallel steps go to `data/logs/`.

Settings (environment variables):

| Variable | Default | Used by |
|---|---|---|
| `AWS_PROFILE` | your default credentials | all |
| `ADMIN_CIDRS` | your public IP `/32` | `mesh`, `restrict`: who may reach the EKS public endpoints |
| `INGRESS_ALLOWED_CIDRS` | your public IP `/32` | `app`: who may reach the storefront |
| `CL_A_NAME`, `CL_A_REGION`, `CL_B_NAME`, `CL_B_REGION` | `dlt-mesh-use1`, `us-east-1`, `dlt-mesh-sae1`, `sa-east-1` | all. If you change them, change `clusters/*.yaml` too. |
| `LOCAL_MS` | `40` | `failover`: a response faster than this came from the local Region |
| `FEDMESH_ICONS` | `auto` | `tui`: `auto` shows logos when the terminal supports Sixel or Kitty graphics (iTerm2, kitty, WezTerm, VS Code, Windows Terminal 1.22+), otherwise text badges; `on` / `off` force it |
| `FEDMESH_MASK` | unset | `tui`: `1` replaces load balancer hostnames and IP addresses with examples, for screenshots |

## Failover drill

`./fedmesh failover` runs this sequence. Press `f` in the TUI to run it there.

1. **Baseline** (15 s): the `ui` pod in us-east-1 calls `http://catalog/health`
   twice a second.
2. **Drain** (60 s by default): `catalog` in us-east-1 is scaled to 0. Every
   call now goes over the east-west gateway to sa-east-1.
3. **Restore**: `catalog` is scaled back to 1 and probed for 15 s more. If you
   stop the drill (Ctrl-C, or `x` in the TUI), it still restores `catalog`.

Each request prints a machine-readable line
(`FM probe t=… phase=drain code=200 ms=118`). The TUI draws these lines, and
the full log is saved in `data/logs/failover-<time>.log`. Result on 27/12/2026
with a 25 s drain:

| Phase | Requests | Failed | Served locally | p50 |
|---|---|---|---|---|
| baseline | 23 | 0 | 56 % | 4 ms |
| drain | 43 | 0 | 4 % | 118 ms |
| restore | 32 | 1 | 37 % | 118 ms |

How to read it:

- **Before the drain, about half the calls already go to sa-east-1.** A global
  Service balances across all its endpoints. Nothing in this sample makes the
  waypoint prefer local endpoints, so expect a mix of ~4 ms (local) and
  ~120 ms (us-east-1 ↔ sa-east-1 round trip).
- **During the drain**, every call crosses Regions and still returns 200.
- **One error during restore is normal.** It happens while the new pod joins
  (a 503 in this run).

To check the endpoints yourself:

```bash
.istio/istio-1.31.0/bin/istioctl --context use1 ztunnel-config services | grep "demo  *catalog "  # 1/1, then 0/0 during the drain
.istio/istio-1.31.0/bin/istioctl --context sae1 ztunnel-config services | grep "demo  *catalog "  # 2/2 (local + remote)
```

In us-east-1, ztunnel only counts local endpoints, so it shows `0/0` during
the drain while requests keep succeeding.

## Load test with Distributed Load Testing on AWS

1. Allow the load generator's egress IPs on the storefront, then run `app`
   again (it is safe to repeat):

   ```bash
   INGRESS_ALLOWED_CIDRS="$(curl -s https://checkip.amazonaws.com)/32,<DLT NAT IP>/32" ./fedmesh app
   ```

2. In Distributed Load Testing on AWS, create a k6 test from
   `loadtest/mesh-targets.js` and set `TARGET_URL` to the us-east-1 URL from
   `./fedmesh endpoints`. The runs below used 3 tasks, concurrency 10, 1 min
   ramp-up and 3 min hold.
3. While it runs, start `./fedmesh failover --seconds 90`.
4. Download the `kpi-*.csv` results to `data/dlt-results/` and draw the
   catalog latency around the drain:

   ```bash
   pip install -r loadtest/requirements.txt
   python3 loadtest/plot_failover.py --csv 'data/dlt-results/kpi-*.csv' \
     --drain-start '2026-09-18 17:12:26' --drain-end '2026-09-18 17:13:54'
   ```

Measured with 30 virtual users against the us-east-1 storefront:

| Run | Requests OK | Failed | `catalog` p50 / p95, steady | `catalog` p50 / p95, drain |
|---|---|---|---|---|
| 18/09/2026 | 3,673 | 2 (0.05 %) | 301 / 740 ms | 803 / 1,928 ms |
| 25/12/2026, new clusters | 3,327 | 3 (0.09 %) | | |

These are storefront page times (the `ui` renders after several backend
calls), so they are higher than the single-hop probe above. In both runs all
the failures were HTTP 500 on `catalog` around the drain and restore.

## Security model

- **No long-lived cross-cluster credential.** Each istiod reads its peer
  through a remote secret whose token lasts 12 hours. The first secret is
  piped into `kubectl apply --server-side` through stdin, so the token is never
  written to disk or to the `last-applied-configuration` annotation.
- **The rotator's IAM role has no IAM permissions.** EKS Pod Identity gives the
  CronJob the role, and `aws eks get-token` only presigns
  `sts:GetCallerIdentity`. An EKS access entry on the peer maps the role to the
  group `fedmesh:token-minter`. That group's only RBAC permission is `create`
  on `serviceaccounts/token` for `istio-reader-service-account` in
  `istio-system`. On its own cluster, the rotator can only `get` and `patch`
  its one remote secret.
- **Revocation.** Recreating `istio-reader-service-account` invalidates every
  token minted for it (tested: old tokens return 401).
- **EKS API endpoints are restricted.** Nodes use the private endpoint. The
  public endpoint is needed only because each rotator calls the peer API
  through its NAT gateway. `./fedmesh mesh` (step `restrict`) allows only
  `ADMIN_CIDRS` and the peer's NAT IPs. Run `./fedmesh restrict` again if your
  IP changes.
- **East-west gateways are restricted** to the peer cluster's NAT IPs through
  `loadBalancerSourceRanges`. Port 15008 accepts only mesh mTLS
  (`ISTIO_MUTUAL`). `./fedmesh` stops instead of creating an open gateway when
  it cannot find the peer's NAT IPs.
- **What a leaked reader token allows.** It belongs to
  `istio-reader-service-account`, which can `get`, `list` and `watch` Secrets,
  Pods, Services and other objects in **every namespace** of the peer cluster.
  The 12-hour lifetime and revocation limit the exposure. Do not federate
  clusters that have different trust levels.
- **Lab CA.** The demo root and its key stay in `data/certs/` (gitignored).
  Only the intermediates go to the clusters (`cacerts` Secret). For
  production, keep the root offline or in AWS Private Certificate Authority.
- **Ingress.** The storefront is plain HTTP on port 80 and accepts only
  `INGRESS_ALLOWED_CIDRS`. The allowlist ConfigMap is created before the
  Gateway, so the load balancer is never open. The upstream `ui` Service is
  changed to `ClusterIP`, so the Gateway is the only way in. Add TLS before
  you expose anything real.
- **Logs and encryption.** `clusters/*.yaml` turns on the EKS `audit` and
  `authenticator` logs and encrypts the node volumes.
- **Supply chain.** Istio, the Gateway API CRDs and the retail store manifest
  are downloaded once and checked against pinned SHA-256 values before
  anything is applied. The rotator image is pinned by digest. It is a
  community image, so build and scan your own for anything beyond a demo.
  Python dependencies are pinned.

## Cost and cleanup

Left running, the lab costs about **US$28 per day** at on-demand list prices
(December 2026). Check your own numbers with the
[AWS Pricing Calculator](https://calculator.aws/).

| Per day | us-east-1 | sa-east-1 |
|---|---|---|
| Amazon EKS control plane | US$2.40 | US$2.40 |
| 3 × `t3.large` nodes | US$5.99 | US$9.68 |
| NAT gateway (hourly charge) | US$1.08 | US$2.23 |
| 2 Classic Load Balancers (ingress, east-west) | US$1.20 | US$1.63 |
| 3 × 40 GB gp3 volumes | US$0.32 | US$0.61 |

Data transfer between Regions, NAT data processing, CloudWatch Logs and the
Distributed Load Testing on AWS stack cost extra.

```bash
./fedmesh down     # type DELETE to confirm; then it offers to delete data/ (demo CA keys)
```

The load balancers are deleted first because leftover load balancers keep
billing and block the VPC delete. If you deployed Distributed Load Testing on
AWS only for this demo, delete its CloudFormation stack too.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `preflight` warns about **VPC Block Public Access** | Your account blocks internet gateway traffic, so public subnets cannot reach the internet and nodes never join. Add `allow-bidirectional` exclusions for the eksctl public subnets after `up` creates them, or turn the block off for the lab. |
| `preflight` says the **VPC or Elastic IP quota is full** | Each cluster needs one VPC and one Elastic IP (NAT gateway). Free one, or ask for a quota increase. |
| Nodes become **NotReady** after `restrict` | The private endpoint is off, so nodes reach the API through the public endpoint, which is now allowlisted. `restrict` turns the private endpoint on; run `./fedmesh restrict` again. |
| `mesh` fails at CreateAccessEntry with **invalid principal** | IAM is still propagating the new role. `./fedmesh` waits and retries up to 2 minutes; run `./fedmesh mesh` again if it still fails. |
| `status` shows the **peer not synced** | Check the remote secret's `fedmesh/rotated-at` time and the logs of the latest `remote-secret-rotator-*` job in `istio-system`. A wrong NAT IP in the allowlist blocks the rotator. |
| `status` shows the **storefront HTTP 000** | Your IP changed. Run `INGRESS_ALLOWED_CIDRS=<new-ip>/32 ./fedmesh app` and `./fedmesh restrict`. |
| `/home` returns 500 after an outage | The in-cluster demo datastores lost their data. Restart them: `kubectl --context use1 -n demo rollout restart deploy/carts deploy/catalog`. |
| ztunnel shows `catalog 0/0` in us-east-1 during the drill | Expected: it only counts local endpoints. See [Failover drill](#failover-drill). |

## Known limitations

These come from Istio 1.31 ambient multicluster:

- Multi-network only. Single-network is not tested.
- Multi-primary only. Primary-remote does not work.
- Waypoints must have the **same name** in every cluster (here: `demo-waypoint`).
- Remote-network load is not evenly balanced (HTTP multiplexing), so one
  remote endpoint can take a large share. This is expected.
- Without a locality setting, a global Service sends part of its traffic to
  the other Region even when local endpoints are healthy.
- Ambient east-west gateways carry only meshed mTLS traffic.

## Repository layout

```
fedmesh                 the CLI (bash)
lib/common.sh           settings, output helpers, pinned downloads
lib/clusters.sh         preflight, up, restrict, down
lib/mesh.sh             CA, Istio install, federation, token rotation
lib/app.sh              observability, retail store app, ingress, endpoints
lib/ops.sh              status, failover drill, probe
tui/                    Textual UI (fedmesh_tui.py), banner art (art.py), logos (assets/)
clusters/               eksctl cluster configs
manifests/              Istio operator configs, app namespace, ingress Gateway
loadtest/               k6 script for Distributed Load Testing on AWS, chart helper
docs/                   architecture diagram (PNG + interactive HTML), TUI screenshot
```

## Third-party software and trademarks

This repository contains only scripts, manifests and the TUI. At run time it
downloads or deploys:

| Component | License | How it is used |
|---|---|---|
| [Istio](https://github.com/istio/istio) 1.31.0 (istioctl, sample addons, cert Makefile) | Apache-2.0 | Downloaded release, checksum-verified |
| [Kubernetes Gateway API](https://github.com/kubernetes-sigs/gateway-api) v1.2.1 CRDs | Apache-2.0 | Downloaded release, checksum-verified |
| [AWS Retail Store Sample App](https://github.com/aws-containers/retail-store-sample-app) v1.6.2 | MIT-0 | Downloaded release, checksum-verified |
| Prometheus and Kiali (Istio sample addons) | Apache-2.0 | Applied from the Istio release |
| [alpine/k8s](https://github.com/alpine-docker/k8s) image | MIT | Rotator CronJob, pinned by digest |
| [Textual](https://github.com/Textualize/textual) | MIT | TUI (`tui/requirements.txt`) |
| pandas, matplotlib (optional charts) | BSD-3-Clause, PSF-based | `loadtest/requirements.txt` |
| [textual-image](https://github.com/lnqs/textual-image) | LGPL-3.0-or-later | TUI logos (`tui/requirements.txt`), installed unmodified from PyPI into `tui/.venv`, not redistributed |
| [pyfiglet](https://github.com/pwaller/pyfiglet) (only to regenerate the banner) | MIT | `tui/requirements-dev.txt` |
| Pillow (only to regenerate the logos) | MIT-CMU | `tui/requirements-dev.txt` |

The TUI banner spells EKS, ISTIO and KIALI in the FIGlet "ANSI Shadow" font
(`tui/render_art.py` writes `tui/art.py`), the same style as the
[EKS Workshop](https://github.com/aws-samples/eks-workshop-v2) banner.

The logos in `tui/assets/` (sources in `tui/assets/src/`, rendered by
`tui/render_icons.py`) come from the
[AWS Architecture Icons](https://aws.amazon.com/architecture/icons/) (Amazon EKS,
Elastic Load Balancing, IAM, CloudWatch), the
[CNCF artwork repository](https://github.com/cncf/artwork) (Istio, Kubernetes,
Prometheus, Envoy) and the [Kiali project](https://github.com/kiali/kiali). They
are shown unmodified, only resized, to identify each component. Amazon Web
Services, AWS, Amazon EKS and the AWS service icons are trademarks of
Amazon.com, Inc. or its affiliates. Istio, Kubernetes, Prometheus and Envoy are
trademarks of The Linux Foundation; Kiali is a trademark of Red Hat, Inc. Their
use here only identifies the technologies and does not imply endorsement.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.
