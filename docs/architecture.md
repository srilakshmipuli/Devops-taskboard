# Architecture — DevOps Task Board on AWS

Three views: the **infrastructure topology**, the **request path**, and the **build/deploy pipeline**. Everything inside AWS is created by Terraform and removable with `terraform destroy`.

---

## 1. Infrastructure topology

```text
                                   INTERNET
                                       │
                          ┌────────────▼────────────┐
                          │    Internet Gateway     │
                          └────────────┬────────────┘
                    0.0.0.0/0 (inbound: none needed)
═══════════════════════════════════════════════════════════════════
 VPC  10.0.0.0/16          Region: ap-south-1 · 2 Availability Zones
═══════════════════════════════════════════════════════════════════
                                       │
                     ┌─────────────────▼──────────────────┐
                     │   PUBLIC SUBNET   10.0.0.0/24 (AZ-a)│
                     │        NAT Gateway ── EIP          │
                     └─────────────────┬──────────────────┘
                                       │ 0.0.0.0/0 — OUTBOUND ONLY
                                       │ (nodes pull images, join cluster)
        ┌─────────────────────────────┴──────────────────────────────┐
        │                 EKS CLUSTER  task-board-eks                │
        │        Kubernetes 1.36 · VPC CNI + enableNetworkPolicy     │
        │        Add-ons: CoreDNS · kube-proxy · Metrics Server      │
        │                                                            │
        │  WORKER NODE SUBNETS (private)                             │
        │  ┌───────────────────────┐  ┌───────────────────────┐      │
        │  │ 10.0.1.0/24  (AZ-a)   │  │ 10.0.2.0/24  (AZ-b)   │      │
        │  │ t3.small nodes (2/2/3)│  │                       │      │
        │  └───────────┬───────────┘  └───────────┬───────────┘      │
        │              └────────────┬─────────────┘                  │
        │                           │                                │
        │   namespace: task-board   │          namespace: tools      │
        │   ┌────────────────────────────────┐   ┌─────────────────┐ │
        │   │ Service  task-board (ClusterIP)│◄──┤ test client /   │ │
        │   │          port 80 → 8080        │8080  load generator│ │
        │   └───────────────┬────────────────┘   └─────────────────┘ │
        │                   │  NetworkPolicies (enforced by CNI):    │
        │   ┌───────────────▼──────────────────────────────┐         │
        │   │ Pods: task-board (HPA 2–5, CPU target 60%)   │         │
        │   │ ┌─────────┐ ┌─────────┐ ┌─────────┐          │         │
        │   │ │ Pod 1   │ │ Pod 2   │ │ … Pod N │          │         │
        │   │ │ v3 image│ │ v3 image│ │         │          │         │
        │   │ └────┬────┘ └────┬────┘ └────┬────┘          │         │
        │   └──────┼───────────┼───────────┼────────────────┘         │
        │          │  liveness : /healthcheck (DB-independent)  │         │
        │          │  readiness: /readyz     (503 if DB down)   │         │
        │          │  egress allowed ONLY: DNS:53 · RDS:5432    │         │
        └──────────┼────────────────────────────────────────────┘         │
                   │ TCP 5432                                             │
                   │ Security Group: source = worker-node SG only         │
        ┌──────────▼───────────────────────────────────────────────┐    │
        │  DB SUBNETS (private, NO internet route at all)          │    │
        │  ┌───────────────────────┐  ┌───────────────────────┐    │    │
        │  │ 10.0.10.0/24  (AZ-a)  │  │ 10.0.11.0/24  (AZ-b)  │    │    │
        │  └───────────┬───────────┘  └───────────┬───────────┘    │    │
        │              └────────────┬─────────────┘                │    │
        │                           ▼                              │    │
        │            ┌────────────────────────────┐               │    │
        │            │ RDS PostgreSQL  taskboard  │               │    │
        │            │ db.t4g.micro · 20 GB gp3   │               │    │
        │            │ encrypted · multi-AZ: off  │               │    │
        │            │ publicly_accessible: false │               │    │
        │            └────────────────────────────┘               │    │
        └─────────────────────────────────────────────────────────┘    │
═══════════════════════════════════════════════════════════════════════
 Shared account resources (also Terraform-managed):
   • ECR repository  task-board        ← docker push :v1 / :v2 / :v3
   • S3 bucket       tfstate (S3 backend: versioned · encrypted ·
                     public-access blocked · use_lockfile=true)
═══════════════════════════════════════════════════════════════════════
```

**Why each network piece exists**

| Piece | Reason |
|---|---|
| NAT gateway in a public subnet | Nodes are private: outbound-only access to pull images / join the cluster; nothing can dial in |
| Two node subnets (one per AZ) | EKS requires ≥ 2 AZs; survived one AZ's failure is out of scope but the layout allows it |
| Two DB subnets, no route table | RDS requirement of 2 AZs; zero internet path by design |
| `enableNetworkPolicy` on the CNI | Kubernetes accepts NetworkPolicy objects even when the CNI ignores them — this switch turns enforcement on |

---

## 2. Request path (read/create task)

```text
 Laptop developer            Inside the cluster
 ────────────────            ─────────────────────────────────────────────
 kubectl port-forward        svc/task-board (ClusterIP :80)
      │                              │
      │                    ingress netpol: ONLY from ns tools, TCP 8080
      │                              │
      │                    ┌──────────▼──────────┐
      │                    │ Pod (v3 image)      │
      │                    │ ThreadingHTTPServer │
      │                    └──────────┬──────────┘
      │                    egress netpol: DNS(kube-system):53, RDS:5432
      │                              │
      │                    ┌──────────▼──────────┐
      │                    │ PostgreSQL (RDS)    │  tasks table:
      │                    │ parameterized SQL   │  id, title, done, created_at
      │                    └─────────────────────┘
      │
 REST API surface (unchanged since v1):
   GET    /                 dashboard (static)
   GET    /healthcheck      liveness  — never touches the DB
   GET    /readyz           readiness — real SELECT 1 round-trip; 503 if DB down
   GET    /api/tasks        list      │ POST /api/tasks          create (title 1–120)
   PATCH  /api/tasks/<id>   update    │ DELETE /api/tasks/<id>   delete
```

---

## 3. Build & deploy pipeline

```text
 app.py (PostgreSQL storage)
      │ docker build          .dockerignore keeps state/secrets out
      ▼
 devops-task-board:v3 ── tag+push ──►  ECR task-board
                                        │ pulled by nodes via
                                        │ node-role: AmazonEC2ContainerRegistryReadOnly
                                        ▼
 k8s/*.yaml ── kubectl apply ──►  Namespace → ConfigMap/Secret →
                                  Deployment (probes) → Service (ClusterIP) →
                                  NetworkPolicies → HPA (owns replica count)
                                        │
 terraform apply ───────────────►  S3 state bucket → VPC/NAT → EKS → RDS → ECR
 terraform destroy ────────────►  everything above, removed (bucket deleted last)
```

---

## 4. Failure behaviors by design

| Failure | System response |
|---|---|
| Pod restarts | Tasks survive (stored in RDS) |
| Database unreachable at startup | App runs, `/readyz` = 503, background retry every 5 s |
| Database dies mid-flight | Pooled connection errors → pool discarded → pods go not-Ready, **not restarted**; recover automatically when DB returns |
| Bad `DB_HOST` config | Rolling update stalls safely: new pod never Ready (`maxUnavailable: 0`), old pods keep serving |
| Unauthorized caller (wrong namespace) | Packet dropped by default-deny + explicit allow-list |
| CPU overload | HPA scales 2→5; scale-in waits out a 300 s stabilization window |
| Two `terraform apply` runs concurrently | Second waits on the S3 lockfile |
