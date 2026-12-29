# Outputs — values other configs, kubectl commands, or humans need.
# Anything sensitive must use `sensitive = true` (the DB password later).

output "vpc_id" {
  description = "The VPC everything lives in"
  value       = aws_vpc.main.id
}

output "public_subnet_id" {
  description = "Subnet hosting the NAT gateway"
  value       = aws_subnet.public.id
}

output "node_subnet_ids" {
  description = "Private subnets for EKS worker nodes"
  value       = [aws_subnet.node_a.id, aws_subnet.node_b.id]
}

output "db_subnet_ids" {
  description = "Private subnets for RDS"
  value       = [aws_subnet.db_a.id, aws_subnet.db_b.id]
}

output "nat_public_ip" {
  description = "Elastic IP of the NAT gateway (your cluster's outbound identity)"
  value       = aws_eip.nat.public_ip
}

# ---- Task 2.4: RDS outputs (values Task 4 will inject into the cluster) ----

output "rds_endpoint" {
  description = "RDS hostname (becomes DB_HOST in the ConfigMap)"
  value       = aws_db_instance.postgres.address
}

output "db_name" {
  description = "Database name (becomes DB_NAME)"
  value       = aws_db_instance.postgres.db_name
}

output "db_username" {
  description = "Master username (becomes DB_USER in the Secret)"
  value       = var.db_username
}

output "db_password" {
  description = "Master password (becomes DB_PASSWORD in the Secret) — SENSITIVE"
  value       = random_password.db.result
  sensitive   = true
}
