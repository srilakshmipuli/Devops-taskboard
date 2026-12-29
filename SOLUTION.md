# DevOps Task Board — Solution Guide

Deploying the **DevOps Task Board** (Python web app) to **Amazon EKS** with **Terraform**, moving task storage from in-process memory to **RDS PostgreSQL**, and proving correctness with a full demonstration matrix.

> Companion docs: [`docs/architecture.md`](docs/architecture.md) (diagrams) · [`readme.md`](readme.md) (original assessment brief) · `docs/evidence/` (screenshots for every check)

---

## 1. What was built

| Layer | Implementation |
|---|---|
| Application | Python stdlib web server; task storage moved from memory to PostgreSQL (`v3` image) |
| Container | `Dockerfile` — `python:3.12-slim`, non-root `app` user, `PYTHONUNBUFFERED=1`, port 8080 |
| Infrastructure | Terraform: S3 remote state, VPC (2 AZs, NAT), EKS 1.36 (`task-board-eks`), RDS PostgreSQL (`db.t4g.micro`, encrypted, private), ECR |
| Kubernetes | 2 namespaces, ConfigMap + Secret, Deployment (probes, rolling update, resources), ClusterIP Service, 4 NetworkPolicies, HPA (2–5 @ 60% CPU) |
| Evidence | 8/8 demonstration checks recorded in `docs/evidence/` |

---

## 2. Repository layout

```text
.
├── devops-task-board/        # Application (app.py, index.html, static/)
├── terraform/                # Main infra: main/vpc/eks/rds/ecr/variables/outputs
├── terraform-state/          # Bootstrap config: creates the S3 state bucket
├── k8s/                      # namespace, configmap, secret.example, deployment,
│                             #   service, networkpolicy, hpa
├── test/                     # Original in-memory API tests (pre-assessment)
├── docs/
│   ├── architecture.md       # Diagrams
│   └── evidence/             # Screenshots named task<N>.<check>.png
├── Dockerfile, .dockerignore, .gitignore
├── SOLUTION.md               # This file
└── readme.md                 # Original brief
```

---

## 3. Prerequisites

- AWS account with permissions for VPC, EKS, EC2, IAM, RDS, S3, ECR
- IAM **user** (not root) with access keys configured via `aws configure`
- Terraform ≥ 1.10 (S3-native state locking), AWS CLI v2, Docker, kubectl 1.36

---

## 4. Setup, step by step

### 4.1 Safety first
Set an AWS Budget alert (Billing → Budgets). EKS + nodes + NAT + RDS bill hourly from creation.

### 4.2 Remote state bucket (bootstrap — the allowed exception)

```powershell
cd terraform-state
terraform init ; terraform apply      # bucket: versioned, encrypted, public-access blocked, Object Lock on
```

### 4.3 Main infrastructure

```powershell
cd ..\terraform
terraform init                        # uses the S3 backend (use_lockfile = true)
terraform apply                       # VPC + EKS + RDS + ECR  (~15–20 min total)
```

Key outputs (also in `outputs.tf`): `rds_endpoint`, `db_username`, `db_password` (sensitive), `ecr_url`, `nat_public_ip`.

### 4.4 Cluster access

```powershell
aws eks update-kubeconfig --region ap-south-1 --name task-board-eks
kubectl get nodes                     # 2 × Ready
kubectl top nodes                     # real numbers = Metrics Server OK
```

### 4.5 Application images

```powershell
docker build -t devops-task-board:v1 .        # from repo root (context includes devops-task-board/)
aws ecr get-login-password --region ap-south-1 | docker login --username AWS --password-stdin 904854373513.dkr.ecr.ap-south-1.amazonaws.com
docker tag  devops-task-board:v1 904854373513.dkr.ecr.ap-south-1.amazonaws.com/task-board:v1
docker push 904854373513.dkr.ecr.ap-south-1.amazonaws.com/task-board:v1
```
`v2` = PostgreSQL storage (Task 3.2). `v3` = readiness-probe fix found during verification (§8.6). All versioned tags; `latest` is never deployed.

### 4.6 Kubernetes deployment

```powershell
cd ..\terraform   # Secret values come from Terraform outputs — run from THIS directory
$pw = terraform output -raw db_password
kubectl create secret generic task-board-db -n task-board `
  --from-literal=DB_USER=taskboard --from-literal=DB_PASSWORD=$pw

cd ..\k8s
kubectl apply -f namespace.yaml
kubectl apply -f configmap.yaml -f deployment.yaml -f service.yaml
kubectl apply -f networkpolicy.yaml          # after pods are healthy
kubectl apply -f hpa.yaml
```

> The Secret is created from the CLI — only `secret.example.yaml` (placeholders) is committed. No credentials live in Git.

### 4.7 Validate the deployment

```powershell
kubectl get pods,svc,hpa,networkpolicy -n task-board
kubectl logs -n task-board -l app=task-board --tail=3 --prefix    # "Database connection established, schema ensured"
kubectl port-forward -n task-board svc/task-board 8080:80         # dashboard: http://localhost:8080
```

---

## 5. Verification matrix (Task 5)

| # | Check | Command (condensed) | Expected result |
|---|---|---|---|
| 1 | Persistence | create tasks → `kubectl rollout restart` → list | Tasks survive — stored in RDS, not process memory |
| 2 | Consistency | port-forward to **each** pod, compare lists | Identical lists on every replica |
| 3 | Failed rollout | patch ConfigMap `DB_HOST` to a wrong value + restart | New pod `0/1` (readiness 503), old pod `1/1` still serving; recover by re-applying ConfigMap |
| 4 | Netpol allowed | curl from a pod in `tools` | 200 + task list |
| 5 | Netpol blocked | curl from a pod in `default` | Timeout, `exit code 28` (dropped, not refused) |
| 6 | Egress blocked | `socket.connect(('example.com',80))` from app pod; DNS lookup | Connection blocked; DNS (53) still works — policy granularity proven |
| 7 | Readiness under DB block | delete `allow-egress-rds` policy; terminate app's DB sessions (`pg_terminate_backend`) | Pods `0/1`, **RESTARTS 0**, `readyz` 503, `healthcheck` 200, endpoints empty; recover by re-applying policy |
| 8 | Autoscaling | `hey -z 4m -c 10 -q 10` from `tools` | REPLICAS 2→5 (at 200%/60% the HPA computes `ceil(2×3.33)=7` → capped at 5); after load + 300 s stabilization, back to 2 |

Full command listings and screenshots: `docs/evidence/` (`task5.1-*.png` … `task5.8-*.png`).

---

## 6. Answers to the assessment questions

**Q (Task 2.1): What could go wrong if two people run `terraform apply` at the same time without state locking?**
Both processes read the same state simultaneously and plan against identical assumptions. Their writes interleave: one apply's resource records are overwritten by the other's, duplicate resources get created in AWS, and the final state can no longer describe reality — corrupted or drifted state that every future plan inherits. Fixing it may require manual state surgery. With `use_lockfile = true`, the second apply waits: one writer at a time.

**Q (Task 4.2): Kubernetes Secrets are base64-encoded. Is that encryption? Who can read a Secret in your cluster?**
No — base64 is **encoding**, trivially reversible, not encryption. Anyone who can `kubectl get secret` (or read etcd) sees the values. Real protection comes from RBAC (who may read Secrets), encryption at rest for etcd, and limiting who has cluster access. In this project the Secret is additionally never committed to Git and injected only as environment variables into the application pods.

---

## 7. Design decisions & documented deviations

| Decision | Rationale |
|---|---|
| **Node type `t3.small` instead of spec'd `t3.medium`** | This AWS Free-plan account can only launch free-tier-eligible instance types (verified via `aws ec2 describe-instance-types --filters Name=free-tier-eligible,Values=true`; evidence: `task2.3-free-tier-evidence.png`). t3.small (2 vCPU/2 GB) is the closest eligible match; all other specs unchanged. |
| ECR `image_tag_mutability = MUTABLE` | Allows honest re-push of a fixed tag during development; tags still versioned (v1/v2/v3), `latest` never used |
| `backup_retention_period = 0` on RDS | Assessment-only cost control; `skip_final_snapshot` per readme |
| VPC CNI `enableNetworkPolicy = "true"` | Without it, NetworkPolicies are accepted but enforced by nothing — checked and verified on the live add-on |
| `/healthcheck` never touches the DB | A DB outage must not cause kubelet to restart healthy pods (proven in check 7) |
| Seed data removed in v2 | v1 seeded 3 demo tasks in memory; a real database starts empty — correct, not a regression |

---

## 8. Troubleshooting log — real incidents hit and resolved

1. **`Duplicate variable declaration`** — variables defined in two `.tf` files in one folder. Lesson: Terraform merges all `.tf` files per directory into one config; declare each variable exactly once (convention: everything in `variables.tf`).
2. **`AccessDenied … no identity-based policy allows s3:CreateBucket`** — the IAM user had no policy attached. Fixed by attaching `AdministratorAccess` (console → IAM → user → Add permissions). Keys don't need regeneration; permissions are evaluated live.
3. **Node group stuck `CREATING` — `InvalidParameterCombination: instance type not eligible for Free Tier`** — found via `aws autoscaling describe-scaling-activities`. Fixed by switching to `t3.small` (§7). The ASG retries silently for ~40 min before failing — check scaling activities, not just node-group status.
4. **`kubectl` would not start (`No application is associated…`, `Access is denied`)** — broken winget install. Fixed with a direct install of the official binary to `%USERPROFILE%\bin` + User PATH.
5. **`getting credentials: exec: executable aws not found`** — kubectl's exec-based auth couldn't find the AWS CLI (per-user install not on PATH for child processes). Fixed by adding the AWS CLI directory to the User PATH and reopening the terminal.
6. **Pods `CreateContainerConfigError` → `fe_sendauth: no password supplied`, retrying every 5 s** — the Kubernetes Secret had been created with an **empty password** because `terraform output` ran in the wrong directory, leaving `$pw` empty. Fixed by recreating the Secret from `terraform/` and restarting the Deployment. Side effect worth keeping: this *is* the failed-rollout behavior — readiness gates the bad pods out while the app keeps retrying without crashing.
7. **Readiness probe reported healthy with a dead database (the big one)** — the v2 readiness check ran a no-op query + an idle commit, which never touches the network, so `/readyz` returned 200 on dead pooled connections. Discovered during check 7 (fresh connections were blocked yet pods stayed Ready). **Fixed in v3**: readiness performs a real `SELECT 1` round-trip. Lesson: a probe that cannot fail is worse than no probe.
8. **Deleting the egress policy didn't flip readiness** — NetworkPolicy enforcement proved **stateful**: established flows kept flowing. New connections were blocked, so the app's pooled connections had to be terminated server-side (`pg_terminate_backend … WHERE usename='taskboard'`) before pods went not-Ready. Production nuance worth documenting: probe checks should be cheap, but must reflect *new* connection reality.
9. **Load generator wouldn't run** — `williamyeh/hey` uses the hey binary as its entrypoint at `/hey`; passing `-- hey …` made hey treat "hey" as the URL (`unsupported protocol scheme`). Fixed with `--command -- /hey -z 4m -c 10 -q 10 <url>`.

---

## 9. Teardown (cost-critical)

```powershell
cd terraform
terraform destroy                    # removes EKS, nodes, NAT, RDS, ECR (force_delete), VPC
# Verify in the console: EKS clusters, EC2 instances, NAT gateways, Elastic IPs, RDS instances = gone

aws ecr describe-images --repository-name task-board --region ap-south-1 || echo "ECR clean"

# LAST, only after destroy succeeded:
aws s3 rb s3://task-board-tfstate-slp-9k2m --force    # empties + deletes the state bucket
```
The state bucket and its bootstrap resources are not part of the main `destroy` — they are removed last, on purpose.

---

## 10. Evidence index (`docs/evidence/`)

| Check | Files |
|---|---|
| 2.1 state bucket | apply success · state-in-bucket · backend-connected · no-local-state |
| 2.2 network | subnets · NAT · route tables |
| 2.3 EKS | nodes Ready · `top nodes` · console · free-tier-eligible types |
| 2.4 RDS | console (encrypted/private) · pod connectivity (psql 18.3) · laptop blocked |
| 3.1 in-memory bug | pod1-has-task · pod2-missing-task · restart-lost-data |
| 3.2 v2 | connection-established logs · task created via RDS |
| 4 | pods/svc/hpa/netpol · dashboard · cross-pod consistency |
| 5 checks | `task5.1` … `task5.8` (8 checks, incl. failed-rollout frames and HPA timelines) |
