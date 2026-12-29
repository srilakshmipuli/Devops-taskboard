# =============================================================================
# Task 2.4 — RDS for PostgreSQL
#
# Spec: db.t4g.micro, 20 GB encrypted, db name taskboard, private-only,
# 5432 open ONLY to the worker nodes' security group, cheap teardown.
# =============================================================================

# readme: "Do not hardcode the database password. Generate it with Terraform."
# Charset rule: RDS rejects /, @, " and spaces in master passwords —
# override_special lists ONLY characters RDS accepts.
resource "random_password" "db" {
  length           = 24
  special          = true
  override_special = "!#$%&*()-_=+<>?"
}

# -----------------------------------------------------------------------------
# Security group: the database's only door.
# Source = the default cluster security group, which is what EKS attaches to
# the worker nodes (no custom node SG exists, so this IS "the SG attached to
# the worker nodes"). Your laptop has no membership in it -> unreachable.
# -----------------------------------------------------------------------------
resource "aws_security_group" "rds" {
  name        = "task-board-db-sg"
  description = "PostgreSQL 5432 from EKS worker nodes only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "PostgreSQL from worker nodes"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.main.vpc_config[0].cluster_security_group_id]
  }

  # Egress left at default allow-all; restricting it is optional hardening.
  tags = { Name = "task-board-db-sg" }
}

# Grouping of the 2 private db subnets (both AZs) RDS requires
resource "aws_db_subnet_group" "main" {
  name       = "task-board-db-subnets"
  subnet_ids = [aws_subnet.db_a.id, aws_subnet.db_b.id]

  tags = { Name = "task-board-db-subnets" }
}

# -----------------------------------------------------------------------------
# The database
# -----------------------------------------------------------------------------
resource "aws_db_instance" "postgres" {
  identifier     = "task-board-db"
  engine         = "postgres"
  instance_class = var.db_instance_class # db.t4g.micro (Graviton, free-tier class)

  allocated_storage = 20 # readme: 20 GB
  storage_type      = "gp3"
  storage_encrypted = true # readme: encrypted at rest

  db_name  = "taskboard" # readme: database name
  username = var.db_username
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.main.name
  publicly_accessible    = false # readme: public access disabled
  multi_az               = false # readme: not required
  vpc_security_group_ids = [aws_security_group.rds.id]

  # Teardown settings — readme, for this assessment only
  skip_final_snapshot = true
  deletion_protection = false

  # Cost control for the assessment: no automated backup storage
  backup_retention_period = 0

  # engine_version omitted on purpose: AWS picks the latest supported
  # PostgreSQL minor — avoids hardcoding a version that ages badly
}
