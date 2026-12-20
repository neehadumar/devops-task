# devops-task

A small Go web service taken all the way from source to a production-shaped deployment: hardened container, CI/CD with security gates, AWS infrastructure as code, Kubernetes with zero-downtime rollouts, a full metrics + logs stack with alerting, and an operational health script.

> **Reviewer TL;DR**
> `make up` → app on <http://localhost:8080>, Grafana on <http://localhost:3000> (login printed by `make env`, stored in `.env`). Dashboards are in the **DevOps Task** folder. `make k8s-up && make k8s-demo` runs the Kubernetes rollout/rollback demo. Everything else is explained below.

---

## Contents

1. [Repository layout](#repository-layout)
2. [Quick start](#quick-start)
3. [Architecture](#architecture)
4. [Step 1 – Application & container](#step-1--application--container)
5. [Step 2 – CI/CD](#step-2--cicd-github-actions)
6. [Step 3 – Terraform (AWS)](#step-3--infrastructure-as-code-terraform)
7. [Step 4 – Kubernetes](#step-4--kubernetes)
8. [Step 5 – Observability](#step-5--observability)
9. [Step 6 – Linux automation script](#step-6--linux-automation-script)
10. [Design decisions](#design-decisions)
11. [Deployment & rollback strategy](#deployment--rollback-strategy)
12. [Security considerations](#security-considerations)
13. [AWS cost estimate](#aws-cost-estimate-monthly)
14. [What I would improve with more time](#what-i-would-improve-with-more-time)
15. [Use of AI tools](#use-of-ai-tools)

---

## Repository layout

```
.
├── cmd/server/                 # main: config, graceful shutdown, -healthcheck probe
├── internal/
│   ├── config/                 # env-var configuration (validated, fail-fast)
│   ├── metrics/                # dependency-free Prometheus registry (counter/gauge/histogram)
│   └── server/                 # routes, instrumentation middleware, JSON access logs
├── Dockerfile  .dockerignore   # multi-stage → distroless, non-root
├── docker-compose.yml          # app + (profile) monitoring stack + (profile) demo traffic
├── .github/workflows/
│   ├── ci.yml                  # PR gate: lint, test+coverage, config validation, build, Trivy
│   ├── release.yml             # main: CI → multi-arch build → ECR → sign → deploy staging → prod
│   └── deploy.yml              # reusable: SSM deploy → smoke test → auto-rollback
├── terraform/
│   ├── bootstrap/              # S3 state bucket (one-time, local state)
│   ├── global/                 # ECR repo, GitHub OIDC provider + CI role
│   └── app/                    # EC2 + SG + IAM + CloudWatch; envs/{staging,production}.tfvars
├── k8s/
│   ├── base/                   # Deployment, Service, Ingress, HPA, PDB, SA, Namespace (PSS restricted)
│   ├── overlays/local/         # k3d overlay; ConfigMap/Secret generators
│   └── k3d-cluster.yaml
├── observability/
│   ├── prometheus/             # scrape config + alert rules
│   ├── alertmanager/           # Slack routing (webhook from a Docker secret)
│   ├── loki/  alloy/           # log storage + collection/parsing
│   └── grafana/                # provisioned datasources + 3 dashboards (JSON)
├── scripts/
│   ├── system_health.sh        # Step 6
│   ├── system_health.cron      # cron alternative
│   ├── systemd/                # service + timer (every 5 min)
│   └── k8s-rollout-demo.sh     # rolling update + rollback with live traffic
├── docs/screenshots/           # evidence: dashboards, CI runs, terraform apply
└── Makefile                    # shortcuts for everything below
```

---

## Quick start

### Prerequisites

| Tool | Version used | Needed for |
|---|---|---|
| Docker + Docker Compose v2 | Docker 27+, Compose 2.24+ | app + observability stack |
| GNU Make, `openssl`, `curl` | any | convenience targets |
| Go | 1.27 (module targets 1.24+) | running tests outside Docker |
| k3d + kubectl | k3d 5.7+, kubectl 1.30+ | Kubernetes step |
| Terraform | 1.10+ (S3 native locking) | AWS step |
| AWS CLI v2 + Session Manager plugin | any | AWS step |

### Run the app and the observability stack

```bash
make up          # = make env + docker compose --profile monitoring --profile demo up -d --build
```

`make env` creates `.env` from `.env.example` with a **random Grafana password** (printed once, kept in `.env`), a placeholder `secrets/slack_webhook_url`, and `k8s/overlays/local/secrets.env`. None of these are committed.

Without Make:

```bash
cp .env.example .env              # set GRAFANA_ADMIN_PASSWORD
mkdir -p secrets && echo "https://hooks.slack.com/services/XXX" > secrets/slack_webhook_url
docker compose --profile monitoring --profile demo up -d --build
```

| What | Where |
|---|---|
| App | <http://localhost:8080>, `/health`, `/metrics` |
| Grafana | <http://localhost:3000> → Dashboards → **DevOps Task** (user `admin`, password from `.env`) |
| Prometheus / Loki / Alertmanager | not exposed on the host by design. Use Grafana → Explore, or `docker compose exec prometheus wget -qO- localhost:9090/api/v1/targets` |

Profiles: `docker compose up` alone starts **only the app** unless `COMPOSE_PROFILES=monitoring` is set (it is, in `.env.example`). The `demo` profile adds a small traffic generator that sends ~5 req/s with ~5% to `/error`, so the dashboards and the error-rate alert have something to show. `make spike` fires 300 errors at once.

### Everyday commands

```bash
make test        # go test -race -cover ./...
make lint        # gofmt, go vet, hadolint, shellcheck
make build       # docker build, prints image size
make scan        # Trivy, fails on CRITICAL
make health      # ./scripts/system_health.sh
make down        # stop (keep data) | make clean = stop + delete volumes
```

---

## Architecture

### CI/CD and AWS deployment

```mermaid
flowchart LR
    dev[Developer] -->|feature branch + PR| gh[(GitHub)]

    subgraph PR["Pull request - ci.yml"]
        direction TB
        l1[gofmt / vet / golangci-lint / govulncheck]
        l2[unit tests -race + coverage gate]
        l3[hadolint / shellcheck / yamllint]
        l4[promtool / amtool / loki / alloy / kubeconform / terraform validate]
        l5[docker build → smoke test → Trivy<br/>fail on CRITICAL, SARIF to Security tab]
    end

    gh --> PR
    PR -->|merge to main| REL

    subgraph REL["Push to main - release.yml"]
        direction TB
        r0[same CI gate - reusable workflow]
        r1[buildx linux/amd64 + linux/arm64<br/>GHA layer cache]
        r2[tags: 0.1.RUN + sha-abc1234<br/>SBOM + provenance + cosign signature]
        r0 --> r1 --> r2
    end

    REL -->|OIDC AssumeRoleWithWebIdentity| iam[IAM role<br/>no static keys]
    r2 -->|push| ecr[(Amazon ECR<br/>immutable tags, scan on push)]

    subgraph DEP["deploy.yml - per environment"]
        direction TB
        d1[find instance by tags] --> d2[SSM Run Command:<br/>deploy-app.sh VERSION]
        d2 --> d3{local /health<br/>within 40s?}
        d3 -- no --> d4[restore previous container]
        d3 -- yes --> d5{external smoke test<br/>/health, version, /metrics}
        d5 -- no --> d6[SSM: deploy-app.sh --rollback]
        d5 -- yes --> d7[done]
    end

    ecr --> DEP
    DEP -->|staging, then production<br/>after required-reviewer approval| ec2

    subgraph AWS["AWS account (Terraform)"]
        ec2[EC2 Amazon Linux 2023<br/>Docker, IMDSv2, no SSH] -->|awslogs driver| cw[(CloudWatch Logs<br/>retention 7-30d)]
        ec2 -->|pull| ecr
    end
    user[Users] -->|HTTP :80| ec2
```

### Kubernetes (local k3d)

```mermaid
flowchart LR
    client[curl / browser] -->|devops-task.localtest.me:8081| lb[k3d load balancer]
    lb --> traefik[Traefik Ingress controller]
    traefik --> svc[Service ClusterIP :80]
    svc --> p1[Pod 1<br/>non-root, read-only FS]
    svc --> p2[Pod 2<br/>non-root, read-only FS]
    hpa[HPA 2-6 replicas<br/>CPU 70%] -.scales.-> deploy[Deployment<br/>RollingUpdate maxSurge 1 / maxUnavailable 0]
    deploy -.manages.-> p1 & p2
    cm[ConfigMap - hashed name] -.envFrom.-> p1 & p2
    sec[Secret from untracked secrets.env] -.envFrom.-> p1 & p2
    ms[metrics-server] -.CPU metrics.-> hpa
    pdb[PDB minAvailable 1] -.protects.-> p1 & p2
```

### Observability data flow

```mermaid
flowchart LR
    subgraph host["Docker host"]
        app[app :8080<br/>/metrics + JSON logs on stdout]
        ne[node-exporter<br/>host /proc /sys /]
        ca[cAdvisor<br/>cgroups, docker]
        dsock[/var/run/docker.sock/]
    end

    subgraph obs["observability network (internal: true)"]
        prom[Prometheus<br/>retention 15d / 5GB]
        am[Alertmanager]
        loki[Loki<br/>retention 7d]
        alloy[Grafana Alloy]
        graf[Grafana]
    end

    prom -- scrape 15s --> app & ne & ca
    prom -- alert rules --> am -->|egress network| slack[Slack #alerts]
    dsock -- discovery + log stream --> alloy
    alloy -- parse JSON, labels:<br/>service, container, level --> loki
    graf -- PromQL --> prom
    graf -- LogQL --> loki
    you[You :3000] --> graf
```

---

## Step 1 – Application & container

### Endpoints

| Method | Path | Response |
|---|---|---|
| GET | `/` | `{"message":"Hello from DevOps Task!","status":"running","version":"<version>"}` |
| GET | `/health` | `200 {"status":"ok"}`; `503 {"status":"draining"}` after SIGTERM |
| GET | `/metrics` | Prometheus text format |
| GET | `/error` | Always `500`. **Off by default**, only registered when `ENABLE_FAULT_ENDPOINT=true`. Used to demo alerts and dashboards. |

Metrics exposed: `http_requests_total{method,path,status}`, `http_request_errors_total{method,path}` (5xx), `http_request_duration_seconds` histogram `{method,path}`, `http_requests_in_flight`, `app_info{version,commit,env}`, `process_start_time_seconds`, `go_goroutines`, `go_memstats_heap_alloc_bytes`.

The `path` label is limited to the known routes. Anything else becomes `path="other"`, so a scanner hitting thousands of random URLs can't create thousands of time series.

### Configuration (environment variables)

| Variable | Default | Notes |
|---|---|---|
| `PORT` | `8080` | 1-65535 |
| `LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error` |
| `APP_ENV` | `development` | appears in every log line and in `app_info` |
| `SHUTDOWN_TIMEOUT` | `10s` | max time to drain in-flight requests |
| `ENABLE_FAULT_ENDPOINT` | `false` | enables `/error` |

Invalid values stop the process at startup with exit code 2. A typo in a manifest should fail the rollout, not quietly fall back to a default.

### Behaviour

- **Structured logs**: one JSON line per request on stdout via `log/slog`, with `time, level, msg, service, version, env, request_id, method, path, route, status, duration_ms, bytes, remote_addr, user_agent`. 5xx is logged at `ERROR`, 4xx at `WARN`, and `/health` and `/metrics` at `DEBUG` so probe and scrape traffic doesn't drown out real requests. `X-Request-ID` is passed through, or generated if missing.
- **Graceful shutdown**: on SIGTERM/SIGINT, `/health` starts returning 503 so load balancers stop sending traffic. `http.Server.Shutdown` then finishes in-flight requests within `SHUTDOWN_TIMEOUT` and the process exits 0.
- **Hardening**: `ReadHeaderTimeout` (slowloris protection), read/write/idle timeouts, and panic recovery that returns 500 and writes an ERROR log line.

### Tests

```bash
go test -race -cover ./...
```

There are 23 test functions (29 cases including subtests). They cover every endpoint, method handling (405), the 404→`other` cardinality guard, the error counter, the log format and levels, request-ID propagation, panic recovery, draining, config validation, histogram bucket maths, label escaping, and concurrent use under `-race`. Coverage is about 98% for `internal/server`, 96% for `internal/config` and 92% for `internal/metrics`. CI enforces at least 80% per package.

### Container image

| Requirement | How |
|---|---|
| Multi-stage, minimal | `golang:1.27.5-alpine` builds a static binary (`CGO_ENABLED=0 -trimpath -ldflags "-s -w"`). The final image is `gcr.io/distroless/static-debian12:nonroot`: no shell, no package manager. |
| **Final image size** | **≈ 10 MB unpacked, 3.6 MB compressed** (the download from the registry): a 6.9 MB static binary on the ~3 MB distroless base. Docker 29's containerd image store shows ~16 MB "disk usage" in `docker image ls`, because it counts both the compressed layers and the unpacked copy; `docker image ls --tree` shows both columns. |
| Pinned base | Both stages are pinned by tag **and** multi-arch digest (`golang:1.27.5-alpine@sha256:…`, `distroless/static-debian12:nonroot@sha256:…`). `:nonroot` is a moving tag, so the digest is what makes the build reproducible. Dependabot bumps tag and digest together weekly. See [Pinning images](#pinning-images-by-digest). |
| Non-root | `USER 65532:65532`. Compose also sets `read_only`, `cap_drop: ALL` and `no-new-privileges`. |
| HEALTHCHECK | `CMD ["/server","-healthcheck"]`. Distroless has no curl, so the binary probes its own `/health`. |
| OCI labels | title, description, version, revision, created, source, licenses, authors. CI also adds labels via `docker/metadata-action`. |
| `.dockerignore` | Allow-list: only `go.mod`, `cmd/`, `internal/` are sent. `.env`, Terraform state and secrets can never reach the build context. |
| Layer caching | `go.mod` is copied first, and BuildKit cache mounts are used for the module and build caches. |
| Multi-arch | The build stage runs on `$BUILDPLATFORM` and cross-compiles with `GOOS/GOARCH`, so arm64 builds need no QEMU emulation. |

#### Pinning images by digest

Both `FROM` lines carry the digest of the multi-arch image index, so amd64 and arm64 builds resolve to the same pinned release. Dependabot updates them. To refresh one by hand:

```bash
docker buildx imagetools inspect golang:1.27.5-alpine --format '{{json .Manifest.Digest}}'
docker buildx imagetools inspect gcr.io/distroless/static-debian12:nonroot --format '{{json .Manifest.Digest}}'
# then replace the @sha256:... part of the matching FROM line in the Dockerfile
```

### docker-compose

`app` publishes `8080:8080` and has a health check, `restart: unless-stopped`, CPU and memory limits and reservations, `stop_grace_period: 15s` (longer than `SHUTDOWN_TIMEOUT`, so Docker never SIGKILLs it mid-drain), a read-only root filesystem, all capabilities dropped, and rotated json-file logs.

---

## Step 2 – CI/CD (GitHub Actions)

### Pull requests – `ci.yml`

| Job | What it enforces |
|---|---|
| **Go** | gofmt, `go vet`, golangci-lint (gosec, revive, errorlint, …), `govulncheck`, `go test -race`, coverage report in the job summary, ≥ 80% per package |
| **Lint files** | hadolint (fails on warnings), shellcheck on every script, yamllint |
| **Validate config** | `docker compose config`, `promtool check config/rules`, `amtool check-config`, `loki -verify-config`, `alloy fmt`, dashboard JSON, `kustomize build` + `kubeconform -strict` |
| **Terraform** | `terraform fmt -check`, `terraform validate` for all three stacks (no credentials needed) |
| **Image** | build with the GHA cache → run the container and smoke-test `/`, `/health`, `/metrics` → Trivy SARIF uploaded to the Security tab → **Trivy gate: the job fails on any CRITICAL** (`.trivyignore` is the documented exception list) |

Trivy runs from its pinned official image (`aquasec/trivy:0.65.0`), not a third-party action, so the scanner's version is exactly what's pinned.

### Push to `main` – `release.yml` → `deploy.yml`

1. **Same CI gate**: `ci.yml` is called as a reusable workflow, so the release path can't skip a check.
2. **Build multi-arch** `linux/amd64,linux/arm64` with Buildx and the `type=gha` layer cache.
3. **Tags**: `MAJOR.MINOR.RUN_NUMBER` (e.g. `0.1.42`, with MAJOR.MINOR taken from the `VERSION` file) **and** `sha-<7 chars>`, computed once in a `version` job so both registries carry identical tags. There is no `latest`. ECR tags are **immutable**, so a version always points at the same bytes. Re-running a workflow reuses the existing image instead of failing on push.
4. **Push to two registries**:
   - **GHCR** (`ghcr.io/neehadumar/devops-task`) on every release, authenticated with the job's short-lived `GITHUB_TOKEN`. It needs no cloud account, so the build, tagging, attestation and signing path is exercised and publicly verifiable even without AWS.
   - **Amazon ECR** using **GitHub OIDC**, once the AWS side exists. The workflow assumes an IAM role scoped to this repo's `main` branch and its `staging`/`production` environments. Pull requests, including from forks, cannot assume it. ECR is the registry the EC2 deploys pull from.
5. **Supply chain**: SBOM and SLSA provenance attestations (`sbom: true`, `provenance: mode=max`) and **keyless Cosign signing** of the image digest. The GHCR job also runs `cosign verify` against this repository's workflow identity, so a bad signature fails the release. Anyone can check it:

   ```bash
   cosign verify ghcr.io/neehadumar/devops-task:<version> \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com \
     --certificate-identity-regexp '^https://github.com/neehadumar/devops-task/'
   ```
6. **Deploy to staging** via SSM Run Command → host-side health gate → external smoke test (`/health`, `/` reports the expected version, `/metrics`) → **automatic rollback** on failure (see [rollback](#deployment--rollback-strategy)).
7. **Deploy the same digest to production**. This is gated by the `production` GitHub Environment with required reviewers, and enabled only when `ENABLE_PRODUCTION_DEPLOY=true`.

`deploy.yml` can also be run by hand (`workflow_dispatch`) with any existing version. That gives a one-click manual rollback to any earlier release.

### Secrets and variables

**No secrets are stored in GitHub.** OIDC replaces AWS access keys, and the GHCR push uses the built-in, per-job `GITHUB_TOKEN` (`packages: write`). Everything else required is a non-sensitive **variable**:

| Name | Scope | Example | Source |
|---|---|---|---|
| `AWS_REGION` | repo variable | `ap-southeast-1` | |
| `AWS_ROLE_ARN` | repo variable | `arn:aws:iam::123456789012:role/devops-task-github-actions` | `terraform -chdir=terraform/global output github_actions_role_arn` |
| `ECR_REPOSITORY` | repo variable | `devops-task` | `… output ecr_repository_name` |
| `ENABLE_PRODUCTION_DEPLOY` | repo variable | `true` / unset | turn on once a production instance exists |

**Until `AWS_ROLE_ARN` is set, Release runs the CI gate and the GHCR publish only.** The ECR push and both deploy stages show as skipped instead of failing, so `main` stays green before any AWS account exists. Setting the variables below turns them on, with no workflow change.

Setup:

```bash
gh variable set AWS_REGION --body ap-southeast-1
gh variable set AWS_ROLE_ARN --body "$(terraform -chdir=terraform/global output -raw github_actions_role_arn)"
gh variable set ECR_REPOSITORY --body devops-task
# GitHub → Settings → Environments: create `staging` and `production`;
# on `production` add Required reviewers (the manual approval gate).
```

### Evidence

**Pull requests.** Every change since the repository went to GitHub went through a PR with the five CI jobs required by branch protection. See any merged PR, e.g. [#17](https://github.com/neehadumar/devops-task/pull/17), or the [Actions tab](https://github.com/neehadumar/devops-task/actions).

**Release on `main` (no AWS needed).** CI gate → version → multi-arch build → push to GHCR → Cosign sign and verify. The ECR and deploy stages are skipped until the AWS variables exist:

![Release run: CI gate, version, GHCR publish green; ECR and deploys skipped](docs/screenshots/ci-release.png)

The published, public package at [`ghcr.io/neehadumar/devops-task`](https://github.com/neehadumar/devops-task/pkgs/container/devops-task), with semver and `sha-` tags on the same digest and a Cosign `.sig` per release:

| Package and tags | Platforms in one release |
|---|---|
| ![GHCR package page](docs/screenshots/ghcr-package.png) | ![linux/amd64 and linux/arm64 in the image index](docs/screenshots/ghcr-package-platforms.png) |

The third "unknown/unknown" entry in the platform list is the SBOM and provenance attestation manifest, not an image.

**Deploy to EC2, smoke test and rollback.**
<!-- TODO(Neehad): add after the AWS session: ci-deploy-summary.png (staging deploy + smoke test) and ci-rollback.png (deliberately broken /health -> automatic rollback) -->
These need the AWS stack from Step 3 and are not yet captured.

---

## Step 3 – Infrastructure as Code (Terraform)

Three stacks, because each has a different lifecycle:

| Stack | Contents | State |
|---|---|---|
| `terraform/bootstrap` | S3 state bucket: versioned, KMS-encrypted, public access blocked, TLS-only policy, old versions expire after 90 days, `prevent_destroy` | local (it's the state bucket itself) |
| `terraform/global` | ECR repository (immutable tags, scan on push, lifecycle policy), GitHub OIDC provider, CI role | S3 |
| `terraform/app` | Everything for **one environment**: EC2, security group, IAM instance profile, CloudWatch log group, EIP, auto-recovery alarm | S3, **one state file per environment** |

**Remote state with locking**: the S3 backend uses `use_lockfile = true`, which is S3-native locking available since Terraform 1.10. It replaces the DynamoDB lock table, which is now deprecated upstream.

### What the app stack builds

- **EC2** (Amazon Linux 2023, AMI resolved from the public SSM parameter) in the **default VPC**. Disk is gp3, encrypted. **IMDSv2 required with hop limit 1**, so containers can't reach instance metadata and borrow the role.
- **Security group**: inbound **80/tcp only**, from `allowed_ingress_cidrs`. **No port 22**: shell access is through SSM Session Manager. Outbound **443 only** (ECR, S3, CloudWatch, SSM and dnf are all HTTPS).
- **IAM instance profile, least privilege**: `ecr:GetAuthorizationToken` (can't be scoped to a resource), pull from **this repository ARN only**, `logs:CreateLogStream/PutLogEvents` on **this log group only**, plus `AmazonSSMManagedInstanceCore` for the SSM agent. There are no access keys anywhere.
- **User data** (cloud-init, gzipped): installs Docker, writes `/usr/local/bin/deploy-app.sh` and its config, installs `system_health.sh` with its systemd timer, and deploys `image_tag` if one is set.
- **Container logs go to CloudWatch** through Docker's `awslogs` driver into `/devops-task/<env>/app`, with **retention of 7 days for staging and 30 for production**.
- **CI role** (global stack): may only `ssm:SendCommand` the `AWS-RunShellScript` document on instances tagged `Project=devops-task`.

### Staging vs production with the same code

```bash
cd terraform/app
terraform init -backend-config=envs/staging.s3.tfbackend
terraform plan  -var-file=envs/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan

terraform init -reconfigure -backend-config=envs/production.s3.tfbackend
terraform plan  -var-file=envs/production.tfvars -out=production.tfplan
```

The differences are only in variables: instance size (t3.micro vs t3.small), log level, log retention (7 vs 30 days), container memory, disk size, and auto-recovery.

### Full run order

```bash
# 0. AWS credentials for an admin/user in your own account
# 1. state bucket (once)
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply -var state_bucket_name=<unique-name>-tfstate

# 2. edit the bucket name in terraform/app/envs/*.s3.tfbackend and create global.s3.tfbackend
cp terraform/global/global.s3.tfbackend.example terraform/global/global.s3.tfbackend
cp terraform/global/terraform.tfvars.example terraform/global/terraform.tfvars   # set github_repository
terraform -chdir=terraform/global init -backend-config=global.s3.tfbackend
terraform -chdir=terraform/global apply

# 3. set GitHub variables (see Step 2), push to main once so an image exists in ECR
# 4. environment(s)
cd terraform/app && terraform init -backend-config=envs/staging.s3.tfbackend
terraform apply -var-file=envs/staging.tfvars -var image_tag=<version from the release run>
terraform output app_url

# 5. clean up
terraform destroy -var-file=envs/staging.tfvars
terraform -chdir=../global destroy   # empty the ECR repo first, or add force_delete
```

### Evidence

<!-- TODO(Neehad): add after running -->
- `docs/terraform-plan-staging.txt`: output of `terraform plan -var-file=envs/staging.tfvars -no-color`
- `docs/screenshots/terraform-apply.png`, `docs/screenshots/aws-app-running.png` (curl of the EIP), `docs/screenshots/cloudwatch-logs.png`

---

## Step 4 – Kubernetes

**k3d** (k3s in Docker) was chosen over kind and minikube because it ships **Traefik as the Ingress controller** and **metrics-server**. The Ingress and the CPU-based HPA work with no extra installs, and both run comfortably on a laptop.

```bash
make k8s-up      # creates the cluster (1 server + 2 agents, host :8081 → ingress),
                 # builds devops-task:0.1.0 and 0.2.0, imports them, applies k8s/overlays/local
curl http://devops-task.localtest.me:8081/      # *.localtest.me resolves to 127.0.0.1
kubectl -n devops-task get deploy,po,svc,ing,hpa,pdb
make k8s-demo    # zero-downtime rolling update + rollback, with live traffic
make k8s-down
```

Port-forward alternative: `kubectl -n devops-task port-forward svc/devops-task 8080:80`.

### What's in the manifests (`k8s/base`)

| Concern | Implementation |
|---|---|
| Replicas / rollout | 2 replicas, `RollingUpdate maxSurge: 1, maxUnavailable: 0`, `minReadySeconds: 5`, `revisionHistoryLimit: 5`, `progressDeadlineSeconds: 120` |
| Probes (all on `/health`) | **startup** (up to 30 s, so slow starts don't trip liveness) · **readiness** every 5 s, 2 failures → removed from endpoints · **liveness** every 10 s, 3 failures → restart. Liveness is deliberately more tolerant than readiness. |
| Graceful termination | `preStop: sleep 5` (native sleep action, because distroless has no `/bin/sleep`) gives kube-proxy and the ingress time to drop the pod before SIGTERM. Then the app drains for up to 20 s, inside `terminationGracePeriodSeconds: 30`. |
| Resources | requests `50m / 32Mi`, limits `250m / 128Mi` |
| Config | `configMapGenerator`: the name includes a content hash, so **a config change triggers a rollout automatically** |
| Secrets | `secretGenerator` reads an **untracked** `k8s/overlays/local/secrets.env` (template: `secrets.env.example`). Nothing sensitive is in git. In production this becomes External Secrets (below). |
| Security | Namespace enforces the **restricted Pod Security Standard**. Pod runs as UID 65532 with `runAsNonRoot`, seccomp `RuntimeDefault`, `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, all capabilities dropped, and no service-account token mounted. |
| Availability | `PodDisruptionBudget minAvailable: 1`; `topologySpreadConstraints` across nodes |
| Autoscaling | `HPA autoscaling/v2`: 2–6 replicas at 70% CPU (of the request). Scale-up is fast (+2 pods per 30 s); scale-down waits 5 minutes to avoid flapping. |

Generate load to watch the HPA react: `kubectl -n devops-task run load --rm -it --image=busybox:1.36 --restart=Never -- sh -c 'while true; do wget -qO- http://devops-task/ >/dev/null; done'`, then `kubectl -n devops-task get hpa -w`.

### Rolling update and rollback

`make k8s-demo` (`scripts/k8s-rollout-demo.sh`) sends a request every 50 ms to the Ingress throughout, and counts failures:

```bash
kubectl -n devops-task set image deployment/devops-task app=devops-task:0.2.0
kubectl -n devops-task rollout status deployment/devops-task
kubectl -n devops-task rollout history deployment/devops-task
kubectl -n devops-task rollout undo deployment/devops-task
kubectl -n devops-task rollout status deployment/devops-task
```

Output of `make k8s-demo` on a 3-node k3d cluster (repeated "Waiting for deployment" lines collapsed; full log in [`docs/k8s-demo.txt`](docs/k8s-demo.txt)). **No request failed during either the update or the rollback**: `maxUnavailable: 0` and the readiness probe keep two ready pods behind the Service the whole time.

```text
./scripts/k8s-rollout-demo.sh

>>> Current state
NAME                          READY   UP-TO-DATE   AVAILABLE   AGE   CONTAINERS   IMAGES              SELECTOR
deployment.apps/devops-task   2/2     2            2           99s   app          devops-task:0.1.0   app.kubernetes.io/name=devops-task

NAME                               READY   STATUS    RESTARTS   AGE   IP          NODE                      NOMINATED NODE   READINESS GATES
pod/devops-task-5884ff774b-l8hl7   1/1     Running   0          99s   10.42.1.3   k3d-devops-task-agent-1   <none>           <none>
pod/devops-task-5884ff774b-r8r7g   1/1     Running   0          99s   10.42.0.4   k3d-devops-task-agent-0   <none>           <none>

NAME                                              REFERENCE                TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
horizontalpodautoscaler.autoscaling/devops-task   Deployment/devops-task   cpu: 2%/70%   2         6         2          99s
{"message":"Hello from DevOps Task!","status":"running","version":"0.1.0"}


>>> Rolling update to devops-task:0.2.0
deployment.apps/devops-task image updated
deployment.apps/devops-task annotated
Waiting for deployment "devops-task" rollout to finish: 0 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
Requests during rolling update: 232 OK, 0 failed
{"message":"Hello from DevOps Task!","status":"running","version":"0.2.0"}


>>> Rollout history
deployment.apps/devops-task 
REVISION  CHANGE-CAUSE
1         initial deploy 0.1.0
2         upgrade to 0.2.0


>>> Rolling back with kubectl rollout undo
deployment.apps/devops-task rolled back
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
Requests during rollback: 238 OK, 0 failed
{"message":"Hello from DevOps Task!","status":"running","version":"0.1.0"}


>>> Final state
NAME                           READY   STATUS        RESTARTS   AGE   IP          NODE                       NOMINATED NODE   READINESS GATES
devops-task-5884ff774b-5wqs7   1/1     Running       0          18s   10.42.0.6   k3d-devops-task-agent-0    <none>           <none>
devops-task-5884ff774b-qqkbn   1/1     Running       0          10s   10.42.1.6   k3d-devops-task-agent-1    <none>           <none>
devops-task-674d5dcff-p9zvl    1/1     Terminating   0          35s   10.42.2.6   k3d-devops-task-server-0   <none>           <none>
```

### How this changes for production on EKS

| Area | Local (k3d) | EKS production |
|---|---|---|
| Ingress | Traefik | **AWS Load Balancer Controller** (`ingressClassName: alb`) with ACM TLS certificates, WAF, and `target-type: ip` so the ALB targets pods directly. Readiness gates keep rollouts zero-downtime. |
| Secrets | `secretGenerator` from an untracked file | **External Secrets Operator** syncing from **AWS Secrets Manager**, using IRSA/Pod Identity. EKS envelope encryption of Secrets with KMS. |
| AWS access from pods | none | **IRSA** or **EKS Pod Identity**: one IAM role per service account, no node-wide credentials. IMDS hop limit 1 on nodes. |
| Node scaling | fixed 3 nodes | **Karpenter** (or Cluster Autoscaler) on mixed On-Demand and Spot, across 3 AZs |
| Pod scaling | HPA on CPU | HPA on CPU **plus** request-rate via KEDA or Prometheus Adapter; PDBs remain |
| Delivery | `kubectl apply -k` | **Argo CD** (GitOps) syncing overlays per environment; Argo Rollouts for canary with automatic analysis on the error-rate SLO |
| Observability | docker-compose stack | kube-prometheus-stack + Loki (S3 backend) + Alloy DaemonSet, or Amazon Managed Prometheus/Grafana |
| Network | open | NetworkPolicies (default-deny), private subnets for nodes, private API endpoint |
| Images | `k3d image import` | ECR with pull-through cache; admission policy (Kyverno) that only allows images **signed by this repo's Cosign identity** |

---

## Step 5 – Observability

Six mandatory components plus Alertmanager, all in `docker-compose.yml` under the `monitoring` profile, all **pinned**:

| Component | Image | Role |
|---|---|---|
| Prometheus | `prom/prometheus:v3.17.0` | scrapes app, node-exporter, cAdvisor and the stack itself every 15 s; evaluates alert rules |
| Alertmanager (bonus) | `prom/alertmanager:v0.35.1` | groups, inhibits and routes alerts to Slack |
| Node Exporter | `prom/node-exporter:v1.13.1` | host CPU, memory, disk, network |
| cAdvisor | `ghcr.io/google/cadvisor:v0.61.1` | per-container CPU, memory, limits, network |
| Loki | `grafana/loki:3.7.11` | log storage (TSDB, schema v13) |
| Grafana Alloy | `grafana/alloy:v1.23.0` | Docker service discovery → tail logs → parse → Loki |
| Grafana | `grafana/grafana:12.4.17` | dashboards and Explore |

All versions are pinned in `docker-compose.yml`, which is the source of truth. Dependabot groups minor and patch bumps into one weekly PR, and CI validates every config against the new images before merge.

### Retention

| Store | Setting |
|---|---|
| Prometheus | `--storage.tsdb.retention.time=15d` **and** `--storage.tsdb.retention.size=5GB`, whichever is reached first. The size cap protects the disk. |
| Loki | `limits_config.retention_period: 168h` (7 days) with `compactor.retention_enabled: true`. Without that flag Loki silently keeps everything. |
| Container json logs | `max-size: 10m`, `max-file: 3` on every service |

### Log collection and labels

Alloy discovers every container through the Docker API and tails its logs. For the app's JSON logs, the pipeline:

1. parses the JSON (`stage.json`),
2. uses the app's own `time` field as the log timestamp,
3. adds `path`, `method`, `status` and `request_id` as **structured metadata**,
4. promotes `level` to a **label**, normalised to lower case. For other containers, `level=` is pulled out of their logfmt lines, so one level filter works across the whole stack.

**Label choices and cardinality.** Every unique combination of labels is a separate Loki stream, and each stream has its own index entries and chunks. Labels must therefore have a small, bounded set of values.

| Field | Label or metadata | Why |
|---|---|---|
| `service`, `container`, `compose_project` | label | ~10 values, needed in almost every query |
| `level` | label | 4 values. "Show me errors" is the first query in any incident |
| `environment` | label (static) | 1 value per deployment |
| `path` | **structured metadata** | Unbounded: `/user/123`, scanners, typos. As a label, one bot could create thousands of streams. Still filterable: `{service="app"} \| path="/error"` |
| `status`, `method` | structured metadata | adds little as a label; filterable anyway |
| `request_id` | structured metadata | unique per request: must never be a label |

The result is about 10 containers × 4 levels, so roughly 40 streams. That number won't grow with traffic.

### Dashboards (provisioned as code)

Datasources (`observability/grafana/provisioning/datasources`) have fixed UIDs. The dashboard provider loads `observability/grafana/dashboards/*.json` with `allowUiUpdates: false`, so the repo is the source of truth.

| Dashboard | Panels |
|---|---|
| **Application – devops-task** (home) | Status, request rate, 5xx %, p95, in-flight, version, uptime · request rate by route and status · 5xx and 4xx % with alert threshold line · **p50/p95/p99** latency · p95 by route · **log volume by level (Loki) and live app logs, side by side under the metrics**, filterable by level, path and free text |
| **Host – Node Exporter** | CPU busy, memory used, root disk, load per core, cores, uptime · CPU by mode · memory (used, cache, available, swap) · load average · usage per filesystem (bar gauge at 80/90%) · free space · disk I/O · network traffic, errors and drops |
| **Containers – cAdvisor** | CPU (cores) · **CPU % of limit** · memory working set · **memory % of configured limit** (time series and current bar gauge) · network I/O · container logs (Loki) |

Taken after `make up` had run for ~10 minutes, with `make spike` fired once (the 5xx jump to ~50% at 02:13):

| | |
|---|---|
| Application | ![Application dashboard](docs/screenshots/dashboard-application.png) |
| Application – logs panel during the spike | ![Application logs panel](docs/screenshots/dashboard-application-logs.png) |
| Host | ![Host dashboard](docs/screenshots/dashboard-host.png) |
| Host – disk and network | ![Host dashboard, disk and network rows](docs/screenshots/dashboard-host-disk-network.png) |
| Containers | ![Containers dashboard](docs/screenshots/dashboard-containers.png) |

### Alerting rules and thresholds

Rules are in `observability/prometheus/rules/alerts.yml` and validated in CI with `promtool`. Alertmanager groups alerts by name, waits 30 s to batch, repeats every 4 h (1 h for critical), and **inhibits** symptoms when the cause is already firing: `AppInstanceDown` suppresses the error-rate and latency alerts, and the critical disk alert suppresses the warning.

| Alert | Condition | `for` | Severity | Why this threshold and duration |
|---|---|---|---|---|
| **AppInstanceDown** | `up{job="app"} == 0` | 1m | critical | With a 15 s scrape, 1 m means 4 missed scrapes in a row: definitely down, not a blip. A 1-minute delay is acceptable for a page. |
| **AppHighErrorRate** | 5xx / all requests on user routes **> 5%**, and traffic > 0.05 req/s | 5m | critical | 5% means one user in twenty sees a failure, which is clearly user-visible. 5 m filters out a single bad deploy probe or a short dependency blip. The minimum-traffic clause stops one failed request at 3 a.m. (1/1 = 100%) from paging anyone. Probe and scrape traffic is excluded so it can't dilute the ratio. |
| **AppHighLatencyP95** | p95 **> 500 ms** | 10m | warning | The service normally answers in under a millisecond, so 500 ms means something is badly wrong (CPU throttling, GC, a noisy neighbour). It's a warning, not a page, because it's slow rather than broken. 10 m because latency is noisier than errors. |
| **HostDiskUsageHigh** | filesystem **> 80%** | 10m | warning | Leaves time to act during working hours. 10 m ignores short spikes from temporary files or compaction. |
| **HostDiskUsageCritical** | filesystem **> 90%** | 5m | critical | Writes to Prometheus TSDB, Loki chunks and Docker layers start failing near full. That's urgent. |
| **HostDiskWillFillIn24h** | `predict_linear` over 6 h < 0 in 24 h | 30m | warning | Catches a fast-filling disk even while it's under 80%. A 6 h window and 30 m `for` avoid false alarms from one large download. |
| **HostHighCpuUsage** | CPU **> 90%** | 15m | warning | Short CPU bursts are normal and healthy. Sustained saturation for 15 m means capacity planning is needed. |
| **HostHighMemoryUsage** | used (via MemAvailable) **> 90%** | 10m | warning | MemAvailable counts reclaimable page cache as free, so this doesn't fire just because Linux is caching. |
| **ContainerMemoryNearLimit** | working set / limit **> 90%** | 5m | warning | Working set is what the OOM killer measures. At 90% sustained, the next spike risks an OOM-kill. Containers without a limit are excluded. |
| **MonitoringTargetDown** | any other `up == 0` | 5m | warning | If node-exporter or cAdvisor is down, host and container alerts can't fire. Monitoring the monitors. |

Slack: put a real incoming-webhook URL in `secrets/slack_webhook_url`. It's mounted as a Docker secret and read with `api_url_file`, so it's never in an env var or in git.

### Hygiene and security

- **Grafana credentials** come from `.env` (`GRAFANA_ADMIN_PASSWORD`, required: Compose refuses to start without it). Sign-up, anonymous access and phone-home are disabled.
- **Only Grafana (3000) and the app (8080) publish ports.** Prometheus, Loki, Alloy, Alertmanager, Node Exporter and cAdvisor are on the `observability` network, which is `internal: true` (no route in or out). Alertmanager also joins an `egress` network so it can reach Slack.
- **All images are pinned** to exact versions, and Dependabot (`docker-compose` ecosystem) proposes upgrades through CI.
- Every service has CPU and memory limits, `no-new-privileges`, and log rotation.

### Host access for cAdvisor and Node Exporter

| Component | Access granted | Why |
|---|---|---|
| node-exporter | `pid: host` | `/proc` must show host processes and stats, not the container's |
| | `/proc:/host/proc:ro`, `/sys:/host/sys:ro` | CPU, memory, load, disk and network counters |
| | `/:/rootfs:ro` + `--path.rootfs` | filesystem sizes for every host mount |
| | **not privileged, no capabilities, read-only root FS** | read-only access is enough |
| cAdvisor | `privileged: true` | upstream's documented requirement for full cgroup v2 stats and per-container metadata. Without it some memory and IO stats come back empty on many kernels. |
| | `/dev/kmsg` device | OOM-kill events |
| | `/:/rootfs:ro`, `/sys:ro`, `/var/run:ro`, `/var/lib/docker:ro` | cgroup files, Docker socket metadata, container layer and log sizes |
| | `--disable_metrics=…`, `--store_container_labels=false` | not a privilege, but limits cardinality (no per-CPU or per-TCP-state series) |
| Alloy | `/var/run/docker.sock:ro` | discovery and log streaming. `:ro` only stops writes to the socket *file*, not API calls, so this is effectively root on the host. In production I'd put a docker-socket-proxy in front that only allows `GET /containers` and `/logs`. |

Known limitation: in Compose, node-exporter shares its own container's network namespace, so the **network panel shows that namespace, not the host NIC**. Using `network_mode: host` fixes this, but it publishes port 9100 on the host and doesn't work on Docker Desktop for macOS. On a real server, node-exporter runs as a systemd service or a hostNetwork DaemonSet.

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Confirm and size it.** On *Application*, the **5xx %** stat and the error-rate panel show how bad it is and when it started. If `AppHighErrorRate` fired, Slack already has the start time.
2. **Narrow it down with metrics.** *Request rate by route and status* shows which `path` and `status` pair grew. Is it every route (a shared dependency or the process itself) or one route (a code path)? *Latency by route* shows whether errors came with slowness, which usually means timeouts rather than fast failures.
3. **Jump to the logs on the same screen.** The *Log lines by level* panel next to it should show an `error` bar matching the 5xx spike. Set the **Log level** variable to `error` (and **Path** to the route from step 2). The *App logs* panel then shows only the failing requests for that time window. Expand a line to see `request_id`, `status`, `duration_ms` and the error message.
4. **Follow one request.** Copy a `request_id` and search for it (`{service="app"} | request_id="…"`) to see every line for that request. The same ID is returned to the client in the `X-Request-ID` header, so a user-reported failure can be matched to its logs.
5. **Rule out the platform.** Open *Containers* for the same time range: is `app` near its **memory limit** or throttled on **CPU % of limit**? Was it restarted? Check *Host* for disk-full or CPU saturation. A host problem explains errors in every container, not just the app.
6. **Correlate with change.** Is the `Version` stat different from before the spike? Did a deploy go out (CI run history)? If the spike started at a deploy, **roll back first** (`deploy.yml` with the previous version, or `kubectl rollout undo`), then investigate.
7. Afterwards: write a short post-incident note, and add an alert or dashboard panel if the signal was hard to find.

To try it: `make spike` (or `curl localhost:8080/error` in a loop), then follow steps 1–4.

---

## Step 6 – Linux automation script

`scripts/system_health.sh` passes `shellcheck` with zero findings, including with `-o all` (every optional check enabled).

```bash
./scripts/system_health.sh --help
./scripts/system_health.sh                          # human-readable
./scripts/system_health.sh --disk 80 --cpu 90 --mem 85
./scripts/system_health.sh --json | jq .            # machine-readable (JSON Lines in the log)
./scripts/system_health.sh --quiet; echo $?         # only [WARNING]/[CRITICAL] lines + exit code
```

| Requirement | Implementation |
|---|---|
| Metrics | **CPU** from two `/proc/stat` samples (busy = total − idle − iowait) · **memory** from `MemAvailable`, not `MemFree`, so page cache isn't counted as used · **every real mounted filesystem** via `df -PTk`, excluding pseudo filesystems (tmpfs, overlay, proc, …) and handling mount points with spaces · **load average** with core count · **top 5 processes by RSS** |
| Log | Appends a timestamped entry to `health_log.txt` (configurable with `--log-file` or `HEALTH_LOG_FILE`). `--json` writes one JSON object per run (JSON Lines), ready for Loki or CloudWatch. |
| Thresholds | `--cpu/--mem/--disk` (warning, defaults 90/85/80) and `--cpu-crit/--mem-crit/--disk-crit` (defaults 95/95/90). Values are validated as integers from 1 to 100, and a critical threshold must be ≥ its warning. |
| Exit codes | `0` healthy · `1` warning · `2` critical · `3` unknown (bad arguments or a missing dependency). These follow the Nagios/Icinga plugin convention, so the script plugs straight into existing monitoring. |
| Log rotation | Size-based: when the file exceeds `--max-log-size` (1 MiB default), it rotates `.1 → .2 → … → .N` (`--keep 5`). Rotation and append run under `flock`, so overlapping runs can't corrupt the file. |
| Robustness | `set -euo pipefail` + `inherit_errexit`; a stale NFS mount can't abort the run; dependencies are checked; `--help` and `--version` |
| Bonus | `HEALTH_WEBHOOK_URL` (env) → Slack/Discord message on warning or critical. A failed notification never changes the exit code. |

Scheduling (every 5 minutes):

```bash
# systemd (preferred): DynamicUser, read-only OS, private /tmp, no capabilities
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/
sudo cp scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
journalctl -u system-health.service

# or cron: see scripts/system_health.cron (runs as `nobody`, flock -n avoids overlaps)
```

A warning (exit 1) is listed in `SuccessExitStatus`. A critical (exit 2) marks the unit **failed**, so it shows up in `systemctl --failed` and node-exporter's systemd collector can alert on it. The Terraform user data installs the script and timer on the EC2 host automatically.

---

## Design decisions

| Decision | Choice | Trade-off / reasoning |
|---|---|---|
| Language | **Go** | Static binary → ~10 MB distroless image (3.6 MB compressed), fast startup, trivial cross-compiling, and a standard library that covers HTTP, JSON logging (`slog`) and graceful shutdown. Python or Node would mean a 60–150 MB image carrying a runtime that has its own CVEs. |
| Metrics library | **Own ~300-line exposition package** instead of `prometheus/client_golang` | The module has **zero third-party dependencies**: nothing for Trivy or govulncheck to flag, and no supply-chain risk. The text format is simple and fully unit-tested (cumulative buckets, escaping, concurrency). The cost is no automatic process/GC collectors. Swapping to `client_golang` is a change confined to one package; I'd do that once the service grows. |
| Final image | **distroless/static** vs Alpine | Distroless has no shell, no package manager and a smaller CVE surface, and the `:nonroot` user is built in. Downside: no shell for `docker exec` debugging. Mitigated with `kubectl debug` or ephemeral containers, and the binary's `-healthcheck` mode replaces curl. Alpine would add ~5 MB, a shell and apk; musl isn't a concern since the binary is static either way. |
| Deploy target | **EC2 + Docker** (as asked) vs ECS vs EKS | EC2: cheapest, Free Tier, full control, but **I** own OS patching and a single instance has a short blip on deploy. **ECS Fargate** would be my real production pick for one stateless service: rolling and blue/green deploys with an ALB, no servers, about 2–3× the cost of a micro instance. **EKS** pays off with many services and a platform team (~$73/month for the control plane before any nodes). |
| Deploy mechanism | **SSM Run Command** vs SSH | No port 22, no SSH keys to rotate or leak, IAM-scoped (by tag) and audited in CloudTrail. |
| Image tags | `MAJOR.MINOR.RUN` + `sha-<git>`, **immutable**, no `latest` | The semver tag reads well for humans and rollbacks. The SHA tag traces back to the exact commit. Immutability means "0.1.42" always means the same bytes, and production deploys the digest staging tested. |
| Secrets | none in git; **OIDC** for CI; Docker secret for Slack; untracked file → `secretGenerator` locally; External Secrets + Secrets Manager on EKS | Every credential is either short-lived (OIDC, 1 h max) or lives outside the repo, injected at runtime. |
| Log labels | low-cardinality labels + structured metadata | See [Log collection and labels](#log-collection-and-labels). |
| Kubernetes distro | **k3d** | Bundled Traefik and metrics-server mean less setup, and the HPA works immediately. kind would need ingress and metrics-server installed. |
| Terraform layout | bootstrap / global / per-env app; **variables + per-env state** instead of workspaces | Separate state files mean a bad staging apply can't touch production. Explicit `-var-file` and `-backend-config` are harder to get wrong than a forgotten `terraform workspace select`. |
| State locking | S3 native (`use_lockfile`) | One fewer resource than DynamoDB, which is deprecated for this purpose. |

---

## Deployment & rollback strategy

**How a release reaches production**

1. A feature branch gets a PR. CI must pass: lint, tests with ≥ 80% coverage, govulncheck, config validation, a built-image smoke test, and the **Trivy CRITICAL gate**. Branch protection requires green checks and one review.
2. Merge to `main`. The same gate runs again (reusable workflow) → multi-arch build → push with immutable tags → SBOM, provenance, signature.
3. **Staging** deploys automatically: host-side health gate → external smoke test that also checks the **running version equals the expected one**.
4. **Production** deploys the **same image** (no rebuild) after a **required reviewer approves** the `production` environment, with the same gates.

**Rollback, from automatic to manual**

| Layer | Trigger | Action | Time |
|---|---|---|---|
| Host (`deploy-app.sh`) | new container not healthy on `localhost/health` within 40 s | remove it, rename and restart the previous container, which is kept stopped until then. No image pull needed. | ~5 s |
| Pipeline (`deploy.yml`) | external smoke test fails (wrong version, SG/routing, `/metrics` missing) | SSM → `deploy-app.sh --rollback` (previous tag is recorded on the host), and the job fails | < 1 min |
| Manual, any version | issue found later | run **Deploy** workflow by hand with an older version (all images stay in ECR, immutable), or `aws ssm start-session` → `deploy-app.sh --rollback` | ~1 min |
| Kubernetes | bad rollout | `maxUnavailable: 0` + readiness probes stop a broken version from receiving traffic; `kubectl rollout undo`; `progressDeadlineSeconds` marks a stuck rollout as failed | seconds |
| Infrastructure | bad Terraform change | `plan` is reviewed in the PR; versioned S3 state can restore a previous state file | – |

**Known limitation:** with one EC2 instance, the old container is stopped before the new one starts (they share port 80), so a deploy causes a few seconds of 503s. The production answer is **two instances behind an ALB** with a rolling deploy (deregister → deploy → health → register), or ECS rolling/blue-green. The Kubernetes setup shows the zero-downtime version.

---

## Security considerations

| Area | Controls |
|---|---|
| **Secrets** | Nothing sensitive in git (`.gitignore`, allow-list `.dockerignore`). CI uses **GitHub OIDC**: no AWS keys exist. Grafana's password comes from an untracked `.env` (random, generated by `make env`). The Slack webhook is a Docker secret read from a file. K8s Secrets come from an untracked file locally and External Secrets + Secrets Manager in production. The health-script webhook comes from an env file with mode 0600. |
| **Image** | distroless, non-root (65532), static binary, zero third-party Go dependencies · **Trivy** in every PR and release with a **CRITICAL gate** · **govulncheck** · **ECR scan-on-push** as a second opinion · SBOM + SLSA provenance · **Cosign keyless signature** (verifiable against this repo's workflow identity) · immutable tags · Dependabot for base images, actions and providers |
| **Runtime** | read-only root FS, `cap_drop: ALL`, `no-new-privileges`, memory/CPU/PID limits · K8s: restricted Pod Security Standard enforced on the namespace, seccomp `RuntimeDefault`, no SA token |
| **IAM** | Instance role: pull from **one** ECR repo, write to **one** log group, plus the SSM agent baseline. CI role: trust limited to this repo's `main` and the `staging`/`production` environments; push to one repo; `SendCommand` only to instances tagged `Project=devops-task` and only with `AWS-RunShellScript`. **IMDSv2 required, hop limit 1**, so containers can't reach the instance's credentials. |
| **Network** | EC2 SG: inbound **80 only** from configurable CIDRs, **no SSH**, outbound **443 only** · monitoring stack on an `internal: true` network, with only Grafana and the app published · app server timeouts against slowloris |
| **Data** | encrypted EBS; state bucket KMS-encrypted, versioned, TLS-only, public access blocked; CloudWatch retention limits how long logs are kept |
| **Supply chain in CI** | actions pinned to major versions with Dependabot updates (next step: pin to commit SHAs); Trivy from a pinned image rather than a third-party action; least-privilege `permissions:` per job |

Not done yet, and would matter for real production: TLS (an ALB with ACM, or Caddy with Let's Encrypt on the instance), a WAF, signature verification at deploy time (`cosign verify` before `docker run`), and a socket proxy for Alloy.

---

## AWS cost estimate (monthly)

Approximate on-demand prices in **ap-southeast-1 (Singapore)**, 730 h/month, excluding tax. Check the [AWS Pricing Calculator](https://calculator.aws/) before relying on these.

**As built (one production instance):**

| Item | Assumption | ≈ USD / month |
|---|---|---|
| EC2 t3.small | 730 h | 19 |
| EBS gp3 | 30 GB | 3 |
| Public IPv4 (EIP) | 730 h × $0.005 | 3.65 |
| CloudWatch Logs | ~2 GB ingested, 30-day retention | 2 |
| ECR | ~1 GB stored | 0.10 |
| Data transfer out | ~20 GB | 2.5 |
| SSM, IAM, S3 state | negligible | < 0.5 |
| **Total production** | | **≈ $30** |
| Staging (t3.micro, 20 GB, 7-day logs) | | ≈ $15 |

**Recommended production shape (HA):** 2 × t3.small in two AZs (~$38) + Application Load Balancer (~$20 + LCUs) + EBS, IPv4 and logs (~$12) comes to **≈ $70–80/month**. On **ECS Fargate** (2 × 0.25 vCPU / 0.5 GB tasks + ALB), roughly **$45–55**. On **EKS**, the control plane alone is ~$73, so ≈ $150+ with nodes, which only makes sense for many services. A 1-year Savings Plan cuts the compute portion by about 30–40%.

---

## What I would improve with more time

- **Zero-downtime on EC2**: two instances in an Auto Scaling group behind an ALB, with instance refresh, or move to ECS Fargate with blue/green deploys through CodeDeploy.
- **TLS everywhere**: ALB + ACM on AWS; cert-manager on Kubernetes.
- **Verify signatures before running**: `cosign verify` in `deploy-app.sh`; a Kyverno policy on Kubernetes.
- **Pin actions and base images by SHA/digest**, with Renovate to keep them current.
- **Helm chart** with staging and production values, deployed by Argo CD (GitOps), with **Argo Rollouts canary** gated on the error-rate SLO.
- **Run the monitoring stack on Kubernetes** with kube-prometheus-stack and a ServiceMonitor for the app (the manifests already carry `prometheus.io/*` annotations).
- **Tracing**: OpenTelemetry SDK → Alloy → Tempo, with exemplars that link latency spikes to traces and `request_id` → `trace_id` log correlation.
- **SLOs**: a 99.9% availability SLO with multi-window burn-rate alerts instead of a fixed 5% threshold.
- **Loki and Prometheus on S3** (or Amazon Managed Prometheus) instead of local disk; Alloy behind a docker-socket-proxy.
- **Ansible playbook** for OS hardening (CIS baseline, unattended security updates, auditd) and to deploy the health script to existing fleets.
- `client_golang` once the service needs runtime and process collectors; `tflint` and `checkov` in CI; Terratest for the modules.

---

## Use of AI tools

I used AI assistants throughout, mainly Claude (Anthropic) as a pair programmer.

- **What the AI did:** scaffolded files, generated the Grafana dashboard JSON, drafted most of this README, and read CI logs and runtime errors with me to find root causes.
- **What I did:** made the design decisions (Go with no third-party dependencies, k3d, SSM instead of SSH, immutable tags, the log label strategy), ran everything myself (CI, `make up`, the dashboards, `make k8s-up` and `make k8s-demo`), and committed and merged every change through a pull request.

**Running it mattered more than reviewing it.** Lint and CI were green, but running the stack exposed four bugs that no static check caught. Each is fixed in its own commit:

- cAdvisor v0.52 dropped every container on Docker 29's containerd image store, leaving the Containers dashboard empty. Fixed by moving to v0.61.1.
- Node Exporter treated Colima's virtiofs share of my home folder as a 58 TB disk and fired the disk alerts. Fixed by excluding host-share and read-only filesystem types.
- The k8s overlay generated the Secret outside the app's namespace, so the pods failed with "secret not found". kubeconform validates schemas, not references.
- The rollout demo script used a Bash 4.4 option and failed on macOS's Bash 3.2.

CI also broke once Go 1.27 was in use: golangci-lint v2.5 and govulncheck v1.1.4 were built for older Go versions and crashed.

AI suggestions weren't always right. One assistant's CI patch fixed the lint crash but missed a second failing job (shellcheck). An early suggestion to skip AWS didn't match the brief's evidence requirements. I checked each suggestion against the logs and the brief before accepting it, and I can explain every part of this submission.

---

## Git workflow

Each step was developed on its own branch (`feat/app`, `feat/container`, `feat/health-script`, `feat/observability`, `feat/k8s`, `feat/terraform`, `feat/ci`, `docs/readme`) as small conventional commits (`feat:`, `ci:`, `build:`, `docs:`), and merged with a merge commit. `git log --graph --oneline` shows the structure. Once the repository was on GitHub, every further change went through a pull request with the CI checks required by branch protection on `main`.
