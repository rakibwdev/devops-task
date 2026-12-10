# DevOps Task: observable, securely deployed web service

A small FastAPI service taken from source to a containerised, CI/CD-deployed, monitored state:
Docker + Compose, GitHub Actions (with security gates), Terraform on AWS (EC2), Kubernetes (kind),
a full Prometheus / Grafana / Loki / Alloy / Node Exporter / cAdvisor stack, and a Linux health script.

> **Status:** Docker build, app, monitoring, and kind rolling update / rollback are verified with real run evidence below. Terraform / AWS was not run in this submission (see [Terraform (AWS)](#terraform-aws)) — no AWS account was set up in the window, so that section is honestly marked as not run rather than faked.

## Contents
1. [Repository layout](#repository-layout)
2. [Architecture](#architecture)
3. [Prerequisites](#prerequisites)
4. [Run locally (app + observability)](#run-locally)
5. [Tests, lint, health script](#tests-lint-and-the-health-script)
6. [CI/CD and required secrets](#cicd-github-actions)
7. [Terraform (AWS)](#terraform-aws)
8. [Kubernetes (kind)](#kubernetes-kind)
9. [Observability walkthrough](#observability)
10. [Design decisions](#design-decisions)
11. [Deployment and rollback strategy](#deployment--rollback-strategy)
12. [Security considerations](#security-considerations)
13. [Monthly AWS cost estimate](#monthly-aws-cost-estimate)
14. [What I would improve](#what-i-would-improve-with-more-time)
15. [AI usage note](#ai-usage-note)

## Repository layout
```
app/                    FastAPI service (config, JSON logging, Prometheus metrics)
tests/                  pytest unit tests
Dockerfile              multi-stage, distroless, non-root
docker-compose.yml      app only (port 8080, healthcheck, restart policy, limits)
docker-compose.monitoring.yml   Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor
monitoring/             Prometheus/Loki/Alloy config, Grafana provisioning + 3 dashboards (JSON)
.github/workflows/      pr.yml (checks) and main.yml (build, push, deploy)
terraform/              EC2 + SG + IAM + CloudWatch + S3 backend; envs/{staging,prod}.tfvars; bootstrap/
k8s/                    Kustomize base + overlays/local, kind-config.yaml
scripts/                system_health.sh, deploy.sh (runs on EC2), systemd units / cron
```

## Architecture
```mermaid
flowchart LR
  dev[Developer] -->|PR| gh[GitHub]
  gh --> pr["PR workflow:<br/>ruff, pytest+coverage,<br/>hadolint, shellcheck,<br/>terraform validate,<br/>build + Trivy (fail on CRITICAL)"]
  gh -->|merge to main| main["Main workflow:<br/>test, buildx amd64+arm64,<br/>tag sha + semver, push,<br/>cosign sign + SBOM"]
  main --> ghcr[(GHCR registry)]
  main -->|OIDC role, no keys| ssm[AWS SSM SendCommand]
  ssm --> ec2["EC2 (Docker)<br/>deploy.sh: pull, run,<br/>smoke test /health,<br/>auto rollback"]
  ghcr -. pull .-> ec2
  ec2 -->|awslogs driver| cwl[(CloudWatch Logs<br/>retention 7/30d)]
  tf[Terraform<br/>S3 state + lockfile] -.provisions.-> ec2
```

```mermaid
flowchart LR
  subgraph K8s["kind cluster (local)"]
    ing[Ingress nginx] --> svc[Service] --> pods["Deployment x2<br/>HPA 2-5"]
  end
  img[docker build + kind load] --> pods
```

```mermaid
flowchart LR
  subgraph host[Docker host]
    app["app :8080<br/>/metrics + JSON logs"]
    ne[Node Exporter] 
    cad[cAdvisor]
    alloy[Grafana Alloy<br/>docker discovery]
  end
  prom[Prometheus<br/>retention 15d] -->|scrape| app
  prom -->|scrape| ne
  prom -->|scrape| cad
  app -- stdout JSON --> alloy -->|push, label: level| loki[Loki<br/>retention 7d]
  prom --> graf[Grafana :3000<br/>provisioned dashboards + alerts rules in Prometheus]
  loki --> graf
```
Only Grafana publishes a port. Everything else sits on an `internal: true` Docker network.

## Prerequisites
Docker (with Compose v2), Python 3.11+ (for tests), `kind`, `kubectl`; for AWS: Terraform >= 1.10
and the AWS CLI. ~4 GB free RAM for the full monitoring stack.

## Run locally
```bash
cp .env.example .env            # set GRAFANA_ADMIN_PASSWORD (required, not committed)
docker compose up --build -d    # app only  ->  http://localhost:8080
curl localhost:8080/            # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
curl localhost:8080/health
curl localhost:8080/metrics | head

# app + full observability stack
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up --build -d
```
Grafana: <http://localhost:3000> (credentials from `.env`). Dashboards are in the **Dashboards**
list: *Application*, *Host (Node Exporter)*, *Containers (cAdvisor)*. Prometheus UI is intentionally
not exposed; to peek: `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml exec prometheus wget -qO- localhost:9090/api/v1/alerts`.

Generate traffic and an error spike:
```bash
for i in $(seq 1 200); do curl -s localhost:8080/ >/dev/null; curl -s localhost:8080/error >/dev/null; done
```
Image size (final): `docker image ls devops-task` -> **104 MB** (`devops-task:1.0.0`, `84990c924691`, verified 2026-12-08; content size 25.2 MB).
## Tests, lint and the health script
```bash
python -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest --cov=app --cov-report=term-missing

shellcheck scripts/*.sh
./scripts/system_health.sh --help
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85            # appends to ./health_log.txt
./scripts/system_health.sh --json --log /tmp/health.json.log      # JSON mode
echo $?   # 0 healthy, 1 warning, 2 critical, 3 usage error
```
Scheduling every 5 minutes: `scripts/systemd/system-health.{service,timer}` (preferred) or
`scripts/systemd/system-health.cron`. Copy the repo to `/opt/devops-task`, then
`sudo cp scripts/systemd/system-health.* /etc/systemd/system/ && sudo systemctl enable --now system-health.timer`.
Log rotation is built in (default: rotate at 1 MiB, keep 5 files). Optional: set `HEALTH_WEBHOOK_URL`
(Slack/Discord) to be alerted on warning/critical.

## CI/CD (GitHub Actions)
**`pr.yml`** (every pull request): ruff lint + format check; pytest with coverage (fails under 80%);
hadolint; shellcheck; `terraform fmt/validate`; `kustomize` render; compose config validation;
image build + **Trivy, failing on CRITICAL** (fixable ones; see decisions); informational HIGH and IaC scans.

**`main.yml`** (push to `main`): tests -> multi-arch build (amd64 + arm64, buildx, GitHub Actions layer
cache) -> push to **GHCR** with tags `sha-<7>`, `<VERSION>` (from the `VERSION` file) and `latest`
(convenience only; deploys use the immutable `sha-` tag) -> keyless **Cosign** signature + SBOM/provenance
attestations -> deploy to EC2 over **SSM** using **GitHub OIDC** -> smoke test and automatic rollback.

### Secrets and variables
| Where | Name | Purpose |
|---|---|---|
| Environment secret (`staging`) | `AWS_ROLE_ARN` | Role from `terraform output github_deploy_role_arn` |
| Environment variable | `AWS_REGION` | e.g. `us-east-1` |
| Environment variable | `DEPLOY_ENV` | `staging` or `prod` (selects the instance by tag) |
| built-in | `GITHUB_TOKEN` | pushes to GHCR (no PAT needed) |

No AWS keys exist anywhere. Make the GHCR package **public** (Package settings) so the instance can
pull without credentials, or add an image-pull secret.

**Evidence — `main.yml` (not yet green end-to-end):** after PR #1 merged on 2026-12-09, the main workflow run showed lint/test passed and multi-arch build + GHCR push passed, but Deploy to EC2 (SSM) failed — expected, because no AWS staging environment / EC2 instance was set up. A deliberately failing deploy showing automatic rollback on EC2 was therefore not demonstrated. Rollback *was* demonstrated on kind instead — see [Kubernetes (kind)](#kubernetes-kind).

## Terraform (AWS)
```bash
# 1) one-time: state bucket (S3 versioned + encrypted)
cd terraform/bootstrap && terraform init && terraform apply -var bucket_name=<globally-unique-name>

# 2) main stack, one state per environment, same code
cd .. && cp backend.hcl.example backend.hcl        # set bucket
terraform init -backend-config=backend.hcl -backend-config="key=staging/terraform.tfstate"
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars
terraform output          # instance_id, app_url, github_deploy_role_arn

# switching environment
terraform init -reconfigure -backend-config=backend.hcl -backend-config="key=prod/terraform.tfstate"
terraform plan -var-file=envs/prod.tfvars

# ALWAYS destroy after testing
terraform destroy -var-file=envs/staging.tfvars
```
What it creates: EC2 (AL2023, IMDSv2 only, encrypted gp3) in the default VPC; security group exposing
**only the app port** (no SSH, use SSM Session Manager); IAM instance profile limited to SSM core +
`logs:PutLogEvents` on one log group; CloudWatch log group with explicit retention; user data that
installs Docker and starts the container through `deploy.sh`; optional GitHub OIDC deploy role
restricted to `refs/heads/main` of this repo and to `ssm:SendCommand` on this instance only.
State: S3 with native locking (`use_lockfile`).

**Evidence — not run:** `terraform plan` / `apply` was not executed and there is no CloudWatch log screenshot in this submission. The Terraform code is present and validated in CI (`terraform fmt/validate`), but no AWS account / S3 state bucket / EC2 instance was set up in the window, so no infrastructure was created and no cost was incurred.

## Kubernetes (kind)
```bash
kind create cluster --name devops --config k8s/kind-config.yaml
docker build -t devops-task:1.0.0 --build-arg APP_VERSION=1.0.0 .
kind load docker-image devops-task:1.0.0 --name devops

# ingress controller + metrics-server (needed by the HPA)
kubectl apply -f https://kind.sigs.k8s.io/examples/ingress/deploy-ingress-nginx.yaml
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deploy metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

# secret is created out-of-band, never committed
kubectl create namespace devops-task --dry-run=client -o yaml | kubectl apply -f -
kubectl -n devops-task create secret generic app-secret --from-literal=APP_SECRET_TOKEN="$(openssl rand -hex 16)"

kubectl apply -k k8s/overlays/local
kubectl -n devops-task rollout status deploy/app
curl http://app.localtest.me/            # via ingress
# or without ingress:  kubectl -n devops-task port-forward svc/app 8080:80
```
**Secrets approach:** the `Secret` is not in Git (`secret.example.yaml` is documentation only and is not part
of the Kustomization). It is created imperatively; the Deployment reads it with `optional: true`. For
production see the EKS section.

### Zero-downtime rolling update and rollback
`maxUnavailable: 0` + `maxSurge: 1` + a readiness probe + a `preStop` sleep mean old pods keep serving
until new pods are Ready.
```bash
# terminal A: continuous traffic, prints any non-200
while true; do curl -s -o /dev/null -w "%{http_code}\n" http://app.localtest.me/ | grep -v 200; sleep 0.2; done

# terminal B: build 1.1.0, load it, roll out
docker build -t devops-task:1.1.0 --build-arg APP_VERSION=1.1.0 .
kind load docker-image devops-task:1.1.0 --name devops
kubectl -n devops-task set image deploy/app app=devops-task:1.1.0
kubectl -n devops-task rollout status deploy/app
curl -s http://app.localtest.me/            # version 1.1.0

# roll back
kubectl -n devops-task rollout history deploy/app
kubectl -n devops-task rollout undo deploy/app
kubectl -n devops-task rollout status deploy/app
curl -s http://app.localtest.me/            # version 1.0.0 again
```
**Evidence — kind rolling update and rollback (verified 2026-12-10, kind 0.33.0, kubectl v1.37.3, node v1.37.0):**

```text
$ kubectl get nodes
devops-control-plane   Ready   control-plane   v1.37.0

$ kubectl -n devops-task get pods
app-7fd84dbf96-f429c   1/1   Running
app-7fd84dbf96-vzw4p   1/1   Running

$ curl -s http://app.localtest.me/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

$ docker build -t devops-task:1.1.0 --build-arg APP_VERSION=1.1.0 .
Successfully tagged devops-task:1.1.0   # image d8202356a984
$ kind load docker-image devops-task:1.1.0 --name devops
$ kubectl -n devops-task set image deploy/app app=devops-task:1.1.0
deployment.apps/app image updated
$ kubectl -n devops-task rollout status deploy/app
deployment "app" successfully rolled out

$ kubectl -n devops-task get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
app-6f8f4b6b6c-n22fq   devops-task:1.1.0
app-6f8f4b6b6c-qzhp5   devops-task:1.1.0
$ curl -s http://app.localtest.me/   # x5, all the same
{"message":"Hello from DevOps Task!","status":"running","version":"1.1.0"}

$ kubectl -n devops-task rollout history deploy/app
REVISION  CHANGE-CAUSE
1         <none>
2         <none>
$ kubectl -n devops-task rollout undo deploy/app
deployment.apps/app rolled back
$ kubectl -n devops-task rollout status deploy/app
deployment "app" successfully rolled out

$ kubectl -n devops-task get pods   # after 10s, old 1.1.0 pod terminated
app-7fd84dbf96-55mz7   1/1   Running
app-7fd84dbf96-f5g42   1/1   Running
$ curl -s http://app.localtest.me/   # x5, all the same
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
```

Note: the Ingress was missing on the first apply because the admission webhook wasn't ready yet (nginx 404); re-applying `k8s/overlays/local` created `ingress/app`. During the rollout and rollback, curls briefly mixed 1.0.0 and 1.1.0 while the old pod was still terminating; after 10 seconds all 5 curls were 1.0.0.

HPA: `kubectl -n devops-task get hpa` (CPU target 70% of the 50m request, 2-5 replicas).

### How this changes on EKS
- **Ingress:** AWS Load Balancer Controller (ALB via `Ingress`) or ingress-nginx behind an NLB; TLS from ACM / cert-manager; ExternalDNS for records.
- **Secrets:** External Secrets Operator (or Secrets Store CSI driver) syncing from AWS Secrets Manager / SSM Parameter Store; envelope encryption of etcd secrets with KMS. No secret values in Git.
- **Identity:** IAM Roles for Service Accounts (IRSA) or EKS Pod Identity, one role per workload, instead of node-wide permissions.
- **Scaling:** Karpenter (or Cluster Autoscaler) for nodes alongside the HPA; multiple AZs with topology spread constraints and the PDB already included.
- **Images:** ECR with immutable tags + scan-on-push; images referenced by digest; admission policy (Kyverno) verifying Cosign signatures.
- **Observability:** `kube-prometheus-stack` + Loki/Alloy as DaemonSet; managed alternatives (AMP / AMG / CloudWatch Container Insights).
- **Delivery:** GitOps (Argo CD / Flux) or Helm with per-environment values; progressive delivery (Argo Rollouts).

## Observability
Provisioned entirely from files (`monitoring/grafana/provisioning` + `dashboards/*.json`), nothing
configured through the UI. Pinned image versions. Grafana admin credentials come from `.env`.

| Component | Role | Retention / notes |
|---|---|---|
| Prometheus | scrapes app, node-exporter, cAdvisor | `--storage.tsdb.retention.time=15d` (+ 2 GB size cap) |
| Loki | log store | `retention_period: 168h` (7d), compactor retention enabled |
| Alloy | Docker service discovery -> Loki | labels: `container`, `service`, `level` |
| Node Exporter | host metrics | mounts `/` read-only, `pid: host` |
| cAdvisor | container metrics | read-only mounts of `/`, `/sys`, `/var/run`, `/var/lib/docker`, `/dev/disk`; `/dev/kmsg` device; **not** privileged |
| Grafana | UI | the only published port (3000) |

**Why node-exporter and cAdvisor need host access:** they read kernel/cgroup data that is not visible
from inside a normal container. I granted read-only bind mounts and (for node-exporter) `pid: host`
rather than `privileged: true`. Alloy reads the Docker socket for discovery; even read-only, a socket
mount is root-equivalent on the host, so that is a documented trade-off (mitigation: a socket proxy).

**Log labels:** only `level` (+ `container`/`service`) are labels. `path`, `method`, `status`
stay inside the JSON line and are filtered at query time (`{service="app"} | json | path="/error"`).
Request paths are unbounded (IDs, scanners), and every distinct label combination creates a new Loki
stream; high cardinality kills ingestion and query performance. `level` has ~4 values and is used in
nearly every investigation. The app also records metrics with the **route template**, not the raw
URL, for the same reason (unknown routes collapse into `unmatched`).

**Dashboards** (screenshots in `docs/`):
- `Application`: request rate, 5xx rate, p50/p95/p99, log volume by level, **plus Loki panels (error logs and all logs) under the metrics, in the same time range**.
- `Host (Node Exporter)`: CPU, memory, disk % per mount, network, load, disk I/O.
- `Containers (cAdvisor)`: CPU and memory per container, **memory as % of configured limit** (red line at 90%), network, limits, container logs.

![Application dashboard](docs/application.png)
![Host dashboard](docs/Host.png)
![Containers dashboard](docs/containers.png)

**Known limitation — Containers dashboard shows "No data" for metric panels on this host:** the host uses Docker's containerd image store (`/var/lib/docker/image/` contains only `identity-cache.db`; there is no `overlayfs/layerdb/` directory), so cAdvisor v0.49.1 cannot identify the read-write layer for Docker containers and exports only `name=""` systemd/root series. The dashboard queries filter on `name!=""`, so the CPU/memory/network panels show "No data". Prometheus is still scraping `cadvisor:8080`, the Application and Host dashboards are unaffected, and the Containers dashboard's Loki container-logs panel does show logs. Trying `--containerd=/run/containerd/containerd.sock --containerd-namespace=moby` did not produce named container series, so this is recorded as a known limitation rather than debugged further.

### Alert rules (`monitoring/prometheus/alerts.yml`)
| Alert | Condition | `for` | Why |
|---|---|---|---|
| AppInstanceDown | `up{job="app"} == 0` | 1m | 4 missed 15s scrapes; ignores a quick restart, still pages fast |
| AppHighErrorRate | 5xx / all requests > 5% | 5m | a few failures are normal; 5m avoids flapping; `clamp_min` avoids divide-by-zero at idle |
| AppHighLatencyP95 | p95 > 500 ms | 10m | latency drifts, so require persistence |
| HostDiskUsageHigh | any real filesystem > 80% | 10m | disks fill slowly; leaves time to act; excludes tmpfs/overlay |
| HostMemoryHigh | available memory < 10% | 10m | uses `MemAvailable`, not "free" |
| ContainerMemoryNearLimit | working set > 90% of limit | 5m | working set is what the OOM killer uses; 5m filters spikes but leaves time before an OOM kill |

Rules are evaluated by Prometheus and visible in its UI/API. (Bonus not done: Alertmanager routing.)

### Walkthrough: "An error spike appears on the Application dashboard. How do I find the cause?"
1. **Scope it** on *Application*: which path (error rate by path panel), when it started, and whether request rate or latency changed too (traffic surge vs. broken dependency vs. bad release).
2. **Read the logs in the same view**: the Loki panel shows `level="error"` lines for the same time window. Narrow with `{service="app", level="error"} | json | path="/error"`; the JSON fields (`status`, `duration_ms`, `exception`) give the failing request details.
3. **Correlate with a release**: compare the spike start with the deploy time (`version` field in startup logs / the `/` endpoint, Actions run time).
4. **Check resources**: *Containers* dashboard (memory vs limit, CPU throttling, restarts) and *Host* dashboard (CPU, memory, disk, network). A container near its memory limit, a full disk, or a saturated CPU points to infrastructure rather than code.
5. **Decide**: code bug after a release -> roll back (see below); resource pressure -> scale or raise limits; external dependency -> follow its status.
6. **Verify** the error rate returns to baseline and the alert resolves.

## Design decisions
- **Python + FastAPI:** quick to write, first-class async, easy Prometheus integration. JSON logging uses only the standard library (one less dependency to patch).
- **Distroless vs Alpine:** distroless (`python3-debian12:nonroot`) has no shell or package manager, fewer CVEs and a built-in non-root user; glibc avoids musl wheel problems. Trade-off: harder to debug (no shell) and the HEALTHCHECK must be a Python one-liner. Alpine would be a bit smaller but musl can break wheels. Builder and runtime both use Python 3.11 so compiled wheels match.
- **Base image pinning:** pinned by version tag; digest pinning is left as a `TODO` in the Dockerfile and is automated through Dependabot's docker ecosystem (digests need a registry lookup I cannot do offline).
- **EC2 vs ECS vs EKS:** the brief asks for the simplest deployment target. One EC2 instance is cheapest and fully free-tier friendly, with no load balancer or NAT cost. ECS Fargate would add managed scheduling and rolling deploys for about $10+/month plus an ALB; EKS costs $73/month for the control plane alone and is justified only with many services. Kubernetes is demonstrated locally instead.
- **GHCR over ECR:** free, tied to the repo and `GITHUB_TOKEN`, no AWS storage cost; ECR is the better choice once everything runs in AWS (IAM pulls, scan-on-push).
- **SSM over SSH:** no inbound port 22, no keys, every command is audited in CloudTrail, and it pairs with OIDC.
- **Tagging:** `sha-<7>` (immutable, what is deployed and what rollback refers to), `<VERSION>` (human-readable release), `latest` (convenience only, never deployed). Bump the `VERSION` file to cut a release.
- **Secrets:** nothing in Git. GitHub environment secrets (only a role ARN, not even a credential), OIDC to AWS, `.env` for local Grafana credentials, out-of-band `kubectl create secret` for Kubernetes.
- **Trivy `ignore-unfixed`:** the gate blocks CRITICAL findings that have a fix available; unfixable base-image CVEs would otherwise block every PR with nothing a developer can do. HIGH is reported but not blocking.
- **Alerts in Prometheus rules** rather than Grafana alerting: versioned as plain files, evaluated next to the data, no UI state.

## Deployment & rollback strategy
**Release:** PR -> checks (lint, tests, scans, validation) -> merge -> image built once, tagged by SHA, signed ->
deployed to the staging environment instance by SSM. The `environment:` block on the deploy job is where
required reviewers (manual approval) are enabled for prod.

**Safety on EC2:** `deploy.sh` pulls the new image first (a failed pull leaves the running container alone),
starts it, polls `/health` for up to 60 s, and on failure **restarts the previously running image** and exits
non-zero, which fails the workflow. The previous/current images are recorded in `/var/lib/app/`.
The container restarts automatically (`--restart unless-stopped`).

**Manual rollback:** re-run the workflow for an older commit (`workflow_dispatch` on that SHA), or on the
instance (via SSM Session Manager): `IMAGE=$(cat /var/lib/app/previous_image) /usr/local/bin/deploy.sh`.
Kubernetes: `kubectl rollout undo deploy/app`.
**Limitation:** a single instance restarts the container during deploys, so there is a few seconds of
downtime on EC2; the Kubernetes setup is the zero-downtime path (see improvements).

## Security considerations
- **Secrets:** none committed; `.env`, `*.tfstate`, `backend.hcl` and real k8s secrets are gitignored; GitHub OIDC replaces long-lived AWS keys.
- **Images:** distroless, non-root (UID 65532), pinned versions, read-only root FS, all capabilities dropped, `no-new-privileges`; Trivy gate on PRs; Cosign signature + SBOM + provenance on release builds; Dependabot for actions/docker/pip/terraform.
- **IAM:** instance role = SSM core + write to one log group only. The GitHub role can only assume from `main` of this repo and can only `SendCommand` to this instance. No static access keys anywhere.
- **Network:** security group opens only the app port (restrict `allowed_cidrs` for prod, ideally put an ALB/CloudFront with TLS in front); no SSH; IMDSv2 enforced; encrypted EBS. In Compose only Grafana is published; monitoring components live on an internal network.
- **Known gaps:** the app serves plain HTTP on EC2 (no TLS), the Docker socket is mounted into Alloy, and Grafana is exposed on HTTP locally. See improvements.

## Monthly AWS cost estimate
Rough, us-east-1, on-demand, verify with the AWS Pricing Calculator.

| Item | Staging (t3.micro) | Production (t3.small) |
|---|---|---|
| EC2 | ~$7.60 | ~$15.20 |
| Public IPv4 address ($0.005/h) | ~$3.65 | ~$3.65 |
| EBS 8 GB gp3 | ~$0.65 | ~$0.65 |
| CloudWatch Logs (low volume, $0.50/GB ingest) | ~$0.50 | ~$1-2 |
| S3 state + requests | < $0.10 | shared |
| **Total** | **~$12** | **~$21-22** |

Not included: data transfer, an ALB (~$17-20/month, recommended for production), Route 53, ACM (free).
The assessment itself costs cents if destroyed right after testing (and may be covered by Free Tier/credits).

## What I would improve with more time
- TLS: ALB or CloudFront + ACM in front of EC2; restrict the security group to the load balancer.
- Zero-downtime on EC2: two instances behind an ALB with rolling deploys, or move to ECS Fargate.
- Pin base images by digest (Dependabot-managed) and add automated semantic releases (release-please).
- Alertmanager with Slack/Discord routing, runbook links in alert annotations, SLO-based burn-rate alerts.
- Tracing with OpenTelemetry + Tempo; log-to-trace correlation (trace IDs in log lines).
- Helm chart with staging/prod values, GitOps (Argo CD), kube-prometheus-stack in the cluster.
- Terraform: separate state accounts, OIDC role per environment, tflint/checkov in CI, ASG instead of a single instance.
- Docker socket proxy for Alloy; read-only Grafana behind an auth proxy; Ansible hardening playbook.
- Integration tests (container + curl) in CI before pushing.

## AI usage note
I used AI assistants to scaffold this repository: Claude generated the initial project from the brief (FastAPI service, Dockerfile, Compose, CI/CD, Terraform, Kubernetes and observability), and I then worked through it with Muse. I ran and verified the parts I am claiming as evidence: the Docker build (devops-task:1.0.0, 104 MB), the app on :8080 (`/` and `/health`), the full monitoring stack (7 containers, Grafana login), the Application dashboard with generated traffic and an /error spike, and the kind rolling update to 1.1.0 and rollback to 1.0.0. I investigated the empty Containers dashboard with Muse, found the host uses Docker's containerd image store with no overlayfs layer database for cAdvisor to read, tried the containerd flag, and decided to record it as a known limitation rather than keep debugging it. I also fixed the Trivy action tag in `pr.yml` (0.28.0 no longer resolves, now v0.36.0), and removed `CHECKLIST.md`. I can explain each file and each change above.
