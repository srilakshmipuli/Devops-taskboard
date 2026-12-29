# SOLUTION — DevOps Task Board on Amazon EKS

**Project:** Deploy the *DevOps Task Board* (a lightweight Python web app) to **Amazon EKS** using **Terraform**, move its task storage from in-process memory to **Amazon RDS for PostgreSQL**, and prove every requirement with live demonstrations.

**Region used:** `ap-south-1` (Mumbai) · **Cluster:** `task-board-eks` · **Kubernetes:** 1.36 · **Images:** `v1`, `v2`, `v3` (versioned, never `latest`)

---

## Table of contents

1. [The problem and the fix](#1-the-problem-and-the-fix)
2. [What one command does what](#2-what-one-command-does-what)
3. [Prerequisites](#3-prerequisites)
4. [Step-by-step build](#4-step-by-step-build)
5. [Verification — the 8 live demonstrations](#5-verification--the-8-live-demonstrations)
6. [Answers to the assessment questions](#6-answers-to-the-assessment-questions)
7. [Design decisions and documented deviations](#7-design-decisions-and-documented-deviations)
8. [Troubleshooting log — real incidents from the build](#8-troubleshooting-log--real-incidents-from-the-build)
9. [Teardown — removing everything safely](#9-teardown--removing-everything-safely)
10. [Evidence index](#10-evidence-index)

Related documents:
- [`docs/architecture.md`](docs/architecture.md) — full diagrams: network topology, request path, deploy pipeline
- [`docs/evidence/`](docs/evidence) — one screenshot per check, named exactly as referenced below
- [`readme.md`](readme.md) — the original assessment brief

---

## 1. The problem and the fix

The application shipped with a **fatal design flaw for Kubernetes**: tasks were stored in a Python variable inside each pod's process.

| Symptom | Why it happens |
|---|---|
| Tasks vanish when a pod restarts | The list lives in process memory; a new process starts empty |
| Two replicas show different task lists | Each pod holds its own private list; Kubernetes routes each user to a random pod |

**The fix (Task 3.2):** all task data moved to a single shared **RDS PostgreSQL** database. Every pod now reads and writes the same data. Both problems disappear — and they were *proven to disappear* in the verification section (checks 1 and 2 below).

This document shows how to rebuild the entire environment from zero, and how to reproduce every proof.

---

## 2. What one command does what

A reviewer who reads only this table still understands the system:

| Command | What it does | Where it runs |
|---|---|---|
| `terraform apply` (in `terraform-state/`) | Creates the S3 bucket that stores Terraform's own state | Once, first |
| `terraform init` (in `terraform/`) | Connects the main configuration to that bucket | Once |
| `terraform apply` (in `terraform/`) | Creates the **entire AWS environment**: VPC, subnets, NAT, EKS cluster + 3 worker nodes, RDS PostgreSQL, ECR | ~15–20 min |
| `docker build` + `docker push` | Packages the app and uploads it to ECR | Per version |
| `kubectl create secret` | Injects the real DB credentials into the cluster | Once |
| `kubectl apply -f k8s/` | Deploys the app: pods, Service, NetworkPolicies, HPA | Per change |
| `terraform destroy` | Removes **everything**, cleanly | At the end |

---

## 3. Prerequisites

| Tool | Version note | Why |
|---|---|---|
| Terraform | **≥ 1.10** | S3-native state locking (`use_lockfile`) needs it |
| AWS CLI | v2 | All infrastructure and EKS access |
| kubectl | 1.35–1.37 | Client skew rule: ±1 of the server version |
| Docker | any recent | Image builds |
| IAM access keys | via `aws configure` | Terraform, AWS CLI, and kubectl all authenticate through them |

**Account note:** this build ran on an AWS **Free plan** account, which restricts EC2 launches to free-tier-eligible instance types — the reason worker nodes are `t3.small` instead of the brief's `t3.medium` (full story in §7).

---

## 4. Step-by-step build

### STEP 1 — Protect yourself first
Create an AWS **Budget alert** (Billing → Budgets → Create budget). EKS control plane, worker nodes, the NAT gateway, and RDS all bill **hourly, whether used or not** (~$0.23/hr combined for this stack). Because everything is in Terraform, tearing down and rebuilding is cheap; leaving it running is not.

### STEP 2 — Create the remote state bucket (bootstrap)

**Why a separate folder:** the main Terraform config must store its state *inside* an S3 bucket — but that bucket can't create itself. A tiny separate configuration (the readme's one allowed exception) creates the bucket before anything else runs.

```powershell
cd C:\Users\SriLakshmiPuli\ScalerSampleProject\terraform-state
terraform init
terraform apply          # creates 5 resources: bucket + versioning + encryption +
                         #   public-access block + ownership controls
```

The bucket (`task-board-tfstate-slp-9k2m`) has: **versioning** (an older state can be recovered), **encryption**, **all four public-access blocks**, and **Object Lock capability** (only settable at creation) for S3-native state locking.

### STEP 3 — Connect the main configuration to it

```powershell
cd C:\Users\SriLakshmiPuli\ScalerSampleProject\terraform
terraform init           # reads backend "s3" from main.tf, uploads state
terraform state list     # prints nothing = correct (no resources yet), no error = backend works
```

### STEP 4 — Build the entire AWS environment

```powershell
terraform plan           # free dry-run: read the resource list before spending money
terraform apply          # ~15–20 min; EKS control plane is the slow part
```

What gets created, in dependency order:

| File | Resources |
|---|---|
| `vpc.tf` | VPC `10.0.0.0/16`, Internet Gateway, 1 public + 2 node + 2 DB subnets across 2 AZs, NAT Gateway + EIP, route tables (public→IGW, nodes→NAT, **DB subnets get no route at all**) |
| `eks.tf` | Cluster `task-board-eks` (1.36) + IAM roles, 4 add-ons — including **`enableNetworkPolicy = "true"` on the VPC CNI** — managed node group `t3.small` min 2 / desired 2 / max 3 |
| `rds.tf` | `random_password` (24 chars, RDS-safe charset), PostgreSQL `db.t4g.micro`, 20 GB **encrypted**, private-only, inbound 5432 **only from the worker nodes' security group** |
| `ecr.tf` | ECR repository `task-board` |

Then connect `kubectl`:

```powershell
aws eks update-kubeconfig --region ap-south-1 --name task-board-eks
kubectl get nodes        # 2 × Ready
kubectl top nodes        # real CPU/memory numbers = Metrics Server works
```

### STEP 5 — Containerize and publish the app

```powershell
cd C:\Users\SriLakshmiPuli\ScalerSampleProject
docker build -t devops-task-board:v1 .
docker login ... (aws ecr get-login-password --region ap-south-1 | docker login --username AWS --password-stdin 904854373513.dkr.ecr.ap-south-1.amazonaws.com)
docker tag   devops-task-board:v1 904854373513.dkr.ecr.ap-south-1.amazonaws.com/task-board:v1
docker push 904854373513.dkr.ecr.ap-south-1.amazonaws.com/task-board:v1
```

The image: `python:3.12-slim`, runs as non-root user `app`, logs to stdout/stderr (`PYTHONUNBUFFERED=1`), serves frontend + REST API on 8080. `.dockerignore` keeps Terraform state, `.git`, and secrets out of the build context.

Repeat the tag/push for `v2` (PostgreSQL storage) and `v3` (readiness fix) as the code evolves.

### STEP 6 — Deploy to Kubernetes

**Create the real Secret from Terraform's output** (run from the `terraform/` directory — see incident §8.6 for why the directory matters):

```powershell
cd C:\Users\SriLakshmiPuli\ScalerSampleProject\terraform
$pw = terraform output -raw db_password
kubectl create secret generic task-board-db -n task-board --from-literal=DB_USER=taskboard --from-literal=DB_PASSWORD=$pw
```

**Apply the manifests in a deliberate order:**

```powershell
cd ..\k8s
kubectl apply -f namespace.yaml
kubectl apply -f configmap.yaml -f deployment.yaml -f service.yaml
kubectl apply -f networkpolicy.yaml     # after pods are healthy — isolates netpol problems
kubectl apply -f hpa.yaml
```

Why this order:
1. **Secret before Deployment** — the Deployment's `envFrom` references it; a missing Secret = pods stuck in `CreateContainerConfigError`.
2. **NetworkPolicies last** — if something breaks before them, it's the app; if after, it's a policy rule. Clean fault isolation.

**Confirm health:**

```powershell
kubectl get pods,svc,hpa,networkpolicy -n task-board
kubectl logs -n task-board -l app=task-board --tail=3 --prefix
# every pod logs:  "Database connection established, schema ensured"
```

`deployment.yaml` contains **no `replicas:` field** — once the HPA is active it owns the count, so re-applying the manifest never fights the autoscaler.

### STEP 7 — See it working

```powershell
kubectl port-forward -n task-board svc/task-board 8080:80
# open http://localhost:8080 — create a task in the dashboard
```

---

## 5. Verification — the 8 live demonstrations

Each check states its goal, the exact commands, the expected result, and the evidence file. Together they prove every claim in the readme.

### Check 1 — Persistence *(data survives pod death)*
```powershell
Invoke-RestMethod -Uri http://localhost:8080/api/tasks -Method Post -ContentType 'application/json' -Body '{"title":"Persistence check 1"}'
kubectl rollout restart deployment/task-board -n task-board
# after rollout completes, list again
```
**Expected:** the created task is still there. In the in-memory v1 this killed it — `task3.1-restart-lost-data.png` shows the "before".
**Evidence:** `task5.1-persistence.png` — in practice the 4 tasks survived **three** separate rollouts.

### Check 2 — Consistency *(every replica sees the same data)*
```powershell
kubectl port-forward -n task-board pod/<POD1> 8081:8080    # terminal A
kubectl port-forward -n task-board pod/<POD2> 8082:8080    # terminal B
Invoke-RestMethod http://localhost:8081/api/tasks          # terminal C
Invoke-RestMethod http://localhost:8082/api/tasks
```
Port-forwarding to a *Service* reaches only one pod — forwarding to each **Pod** is how replicas are compared.
**Expected:** identical lists. **Evidence:** `task5.2-consistency.png`.

### Check 3 — Failed rollout *(bad config can't hurt users)*
```powershell
'{"data":{"DB_HOST":"wrong-host.example.com"}}' | Set-Content "$env:TEMP\bad-db-host.json"
kubectl patch configmap task-board-db-config -n task-board --patch-file "$env:TEMP\bad-db-host.json"
kubectl rollout restart deployment/task-board -n task-board
kubectl get pods -n task-board
```
**Expected:** a new pod appears `0/1` (readiness 503) while the old pod stays `1/1` and **keeps serving** — `maxUnavailable: 0` means the rollout stalls safely instead of cutting capacity. Recover by re-applying the original ConfigMap.
**Evidence:** `task5.3-failed-rollout.png`, `task5.3-recovered.png`.

### Check 4 — NetworkPolicy allowed *(the one permitted path)*
```powershell
kubectl run test-client -n tools --image=curlimages/curl --restart=Never --command -- sleep 3600
kubectl exec test-client -n tools -- curl -s --max-time 5 http://task-board.task-board.svc.cluster.local/api/tasks
```
**Expected:** full task list — ingress from the `tools` namespace is allowed on TCP 8080.
**Evidence:** `task5.4-netpol-allowed.png`.

### Check 5 — NetworkPolicy blocked *(default-deny actually denies)*
```powershell
kubectl run default-client -n default --image=curlimages/curl --restart=Never --command -- sleep 3600
kubectl exec default-client -n default -- curl -s --max-time 5 http://task-board.task-board.svc.cluster.local/api/tasks
echo "exit code: $LASTEXITCODE"
```
**Expected:** no output, `exit code: 28` (curl timeout) — the packet was **dropped**, not refused.
**Evidence:** `task5.5-netpol-blocked.png`.

### Check 6 — Egress locked down *(app pods cannot reach the internet — but can still resolve DNS)*
```powershell
@"
import socket
s = socket.socket(); s.settimeout(5)
try:
    s.connect(('example.com', 80)); print('REACHED INTERNET - policy FAILED')
except Exception as e:
    print('BLOCKED -', type(e).__name__)
"@ | kubectl exec -i deploy/task-board -n task-board -- python3 -

kubectl exec deploy/task-board -n task-board -- python3 -c "import socket; print('DNS OK ->', socket.gethostbyname('example.com'))"
```
**Expected:** `BLOCKED - TimeoutError` **and** `DNS OK -> <ip>` — the egress policy allows exactly DNS (53) and RDS (5432), nothing else. The contrast proves granularity.
**Evidence:** `task5.6-egress-blocked.png`.

### Check 7 — Readiness under database block *(not-Ready, but never restarted)*
```powershell
kubectl delete networkpolicy allow-egress-rds -n task-board
# force the app's pooled DB connections to close:
kubectl run dbkill -n default --image=postgres:16-alpine --restart=Never --rm -i -- `
  psql "host=$ep port=5432 dbname=taskboard user=taskboard password=$pw sslmode=require" `
  -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename='taskboard' AND pid <> pg_backend_pid();"
kubectl get pods -n task-board
```
**Expected within ~60 s:** both pods `0/1 Running` with **`RESTARTS 0`**, Service endpoints empty, and the probe split in full view:
```text
readyz      -> 503     (DB-dependent — pod pulled from Service)
healthcheck -> 200     (DB-independent — liveness never restarts the pod)
```
Recover with `kubectl apply -f networkpolicy.yaml`; pods return to `1/1` with restarts still at zero.
**Evidence:** `task5.7-not-ready-no-restarts.png`, `task5.7-recovered.png`, `task5.7-data-survives.png` (app 503 while a direct psql query shows all tasks intact).

### Check 8 — Autoscaling *(scale out under load, back down after)*
```powershell
kubectl run loadgen -n tools --image=williamyeh/hey --restart=Never --command -- /hey -z 4m -c 10 -q 10 http://task-board.task-board.svc.cluster.local/api/tasks
kubectl get hpa -n task-board -w
```
**Observed live:** `1%/60%` → `152%` (2 replicas) → `211%` (4) → `200%` (5, capped) → load ends → `49% → 12% → 1%` with replicas **held at 5** through the 300 s stabilization window → back to 2.
The HPA math: at 200%/60% it requests `ceil(2 × 200/60) = 7` replicas, clipped to `maxReplicas`.
**Evidence:** `task5.8-scale-out.png`, `task5.8-scale-in.png`.

---

## 6. Answers to the assessment questions

### Q1 (Task 2.1): What could go wrong if two people run `terraform apply` at the same time without state locking?

Both processes read the **same** state file simultaneously and plan against identical assumptions. Then their writes interleave:

1. **Duplicate infrastructure** — both creates try to materialize the "same" resources; one may win, the other may orphan real AWS resources that no state file tracks.
2. **Corrupted state** — the two processes overwrite each other's serial numbers and resource records; the final state file may describe a mixture of both runs and the real world may match neither.
3. **Every future plan inherits the damage** — Terraform now *trusts* a wrong record, so the next apply may "fix" things that aren't broken or ignore things that are, sometimes requiring manual state surgery.

State locking (`use_lockfile = true`, S3-native in Terraform ≥ 1.10) makes the second apply **wait** for the lock instead of racing. The bucket also has versioning, so even a bad apply's state can be rolled back to the previous version.

### Q2 (Task 4.2): Kubernetes Secrets are base64-encoded. Is that encryption? Who can read a Secret?

**No — base64 is encoding, not encryption.** It is trivially reversible with `kubectl get secret ... -o jsonpath` or any base64 decoder; it exists only to carry binary-safe bytes through YAML. Decoding it grants zero protection.

**Who can read a Secret:** anyone with Kubernetes RBAC permission to `get secrets` in that namespace, and anyone with read access to etcd (where all objects live). Real protection layers are: RBAC (restrict *who* may read), etcd encryption-at-rest, and keeping Secrets out of Git entirely. This project applies all three: the real Secret is created from the CLI using Terraform's output, only `secret.example.yaml` with placeholders is committed, and the values reach pods strictly as environment variables.

---

## 7. Design decisions and documented deviations

| Decision | Why |
|---|---|
| **Node type `t3.small` instead of the brief's `t3.medium`** | This AWS **Free plan** account only launches free-tier-eligible instance types — verified with `aws ec2 describe-instance-types --filters Name=free-tier-eligible,Values=true`, which listed `t3.small` but not `t3.medium` (evidence: `task2.3-free-tier-evidence.png`, plus the ASG failure screenshot). `t3.small` (2 vCPU / 2 GB) is the closest eligible match; every other spec is unchanged. |
| Kubernetes **1.36** | In EKS **standard support** until 2027-08-02 (1.34 and older had just crossed into billed extended support at build time). |
| VPC CNI `enableNetworkPolicy = "true"` | The readme's own warning: without it, NetworkPolicies are accepted by the API but enforced by nothing. Verified on the live add-on config. |
| `/healthcheck` is DB-independent, `/readyz` does a real `SELECT 1` | Keeps a database outage from restarting healthy pods, while still detecting real DB loss (see §8.6 — the naive version of this check was a real bug). |
| Table created with `CREATE TABLE IF NOT EXISTS` | Multiple pods may start together; DDL is serialized by Postgres, so this is race-safe and never drops data. |
| No seed tasks in v2+ | v1 seeded 3 demo tasks in memory; a real database starts honestly empty. |
| ECR `MUTABLE` + `force_delete` | Re-pushing a fixed tag during development stays possible; `terraform destroy` cleans the repo (readme 6.2). |
| `backup_retention_period = 0`, `skip_final_snapshot` | Assessment-only cost settings, explicitly permitted by the brief. |

---

## 8. Troubleshooting log — real incidents from the build

Each entry: symptom → root cause → fix. These all happened during this build; none are hypothetical.

**8.1 `Duplicate variable declaration`**
Terraform merges every `.tf` file in a directory into one configuration — a variable declared in both `main.tf` and `variables.tf` collides. Fix: one declaration, in `variables.tf`. Lesson: filenames mean nothing to Terraform; only the folder matters.

**8.2 `AccessDenied … no identity-based policy allows s3:CreateBucket`**
The IAM user existed and authenticated (keys valid) but had **no policy attached**. Fixed in the console: IAM → user → Add permissions → `AdministratorAccess`. No key regeneration needed — permissions apply immediately.

**8.3 Node group stuck `CREATING` for 30+ minutes with zero instances**
`kubectl`-visible status said nothing. The real error lived in `aws autoscaling describe-scaling-activities`: `InvalidParameterCombination — instance type not eligible for Free Tier`. The Free plan silently refuses `t3.medium` launches while the node group retries ~40 min before failing. Fix: `t3.small` (§7). Lesson: for EKS, node-group health lives one level below the surface API.

**8.4 `kubectl` won't launch on Windows (`No application is associated…`, `Access is denied`)**
A broken winget installation left a dead stub. Fixed by installing the official binary directly into `%USERPROFILE%\bin` and adding it to the User PATH.

**8.5 `getting credentials: exec: executable aws not found`**
The kubeconfig's exec-based authentication shells out to the `aws` CLI — which wasn't on PATH for child processes (per-user install). Fixed by adding the AWS CLI directory to the User PATH and reopening the terminal. Lesson: `aws` working in *your* shell doesn't mean child processes can find it.

**8.6 Pods stuck `CreateContainerConfigError` → then `fe_sendauth: no password supplied`, retrying every 5 s**
The Kubernetes Secret was created with an **empty password** — because `terraform output` was run from the home directory instead of `terraform/`, so `$pw` was empty, and `kubectl create secret` happily stored nothing. Fixed by recreating the Secret from the correct directory and restarting the Deployment. Silver lining: the app behaved exactly as designed — logged the auth failure without credentials, retried every 5 s, kept serving 503 on `/readyz` without crashing.

**8.7 Readiness probe reported *healthy* while the database was unreachable (the significant one)**
During check 7, deleting the egress policy blocked all *new* connections to RDS — yet pods stayed `1/1` and `/readyz` returned 200. Postgres's `pg_stat_activity` showed **zero** application sessions. Root cause: the v2 readiness check ran a **no-op query plus a commit on an idle pooled connection**, which never touches the network — a probe that structurally cannot fail. **Fixed in v3:** readiness performs a genuine `SELECT 1` round-trip, so a dead pool fails immediately and the pod is pulled from the Service. Lesson: a health check that cannot fail is worse than none — it converts an outage into silent false confidence.

**8.8 Deleting the NetworkPolicy alone didn't disrupt anything**
NetworkPolicy enforcement proved **stateful**: established flows kept flowing; only new connections were blocked. The demonstration needed the app's server-side sessions terminated (`pg_terminate_backend`) before pods went not-Ready. Worth knowing operationally: policy changes reliably gate *new* traffic; existing sessions depend on the enforcer's flow handling.

**8.9 Load generator refused to start (`unsupported protocol scheme ""`, then `StartError`)**
The `williamyeh/hey` image's entrypoint **is** the hey binary at `/hey`. Passing `-- hey …` made hey treat the word "hey" as the URL; passing `--command -- hey …` couldn't resolve the binary. Fix: `--command -- /hey -z 4m -c 10 -q 10 <url>`.

---

## 9. Teardown — removing everything safely

```powershell
cd C:\Users\SriLakshmiPuli\ScalerSampleProject\terraform
terraform destroy        # ~5–10 min: removes EKS, nodes, NAT, RDS, ECR, VPC
```

Then verify in the AWS Console that **EKS clusters, EC2 instances, NAT gateways, Elastic IPs, and RDS instances are all gone** (these are the hourly billers).

Finally — and only after `destroy` succeeded — remove the state bucket:

```powershell
aws s3 rb s3://task-board-tfstate-slp-9k2m --force
```

The bucket is deliberately **not** part of the main destroy: state must outlive the resources it describes, and deleting it last prevents destroying infrastructure whose state you might still need.

---

## 10. Evidence index

Screenshots live in `docs/evidence/`, named to match the checks:

| Task | Files |
|---|---|
| 2.1 State bucket | `task2.1-apply-success` · `task2.1-state-in-bucket` · `task2.1-backend-connected` · `task2.1-no-local-state` |
| 2.2 Network | `task2.2-subnets` · `task2.2-nat` · `task2.2-routes` |
| 2.3 EKS | `task2.3-nodes` · `task2.3-top` · `task2.3-console` · `task2.3-free-tier-evidence` |
| 2.4 RDS | `task2.4-rds-console` · `task2.4-pod-connectivity` · `task2.4-laptop-blocked` |
| 3.1 In-memory bug | `task3.1-pod1-has-task` · `task3.1-pod2-missing-task` · `task3.1-restart-lost-data` |
| 3.2 PostgreSQL v2 | `task3.2-v2-logs` · `task3.2-v2-task-created` |
| 4 Deployment | `task4-resources` · `task4-dashboard` · `task4-consistency` |
| 5 Checks | `task5.1` … `task5.8` as referenced in §5 (incl. HPA timeline and scale-in) |
