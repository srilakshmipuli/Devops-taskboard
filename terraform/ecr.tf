# =============================================================================
# Task 1.2 companion — ECR repository for the application images (v1, v2)
# Readme's recommended registry: Amazon ECR, repo created with Terraform.
# Worker nodes pull from it via the node role's AmazonEC2ContainerRegistryReadOnly
# policy — no imagePullSecrets needed in Kubernetes.
# =============================================================================

resource "aws_ecr_repository" "app" {
  name = "task-board"

  # Versioned tags (v1, v2) are the readme rule; MUTABLE lets us re-push a
  # fixed v1 during development. IMMUTABLE would be stricter but punishes
  # honest rebuilds during the assessment.
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true # free vulnerability scan on every push
  }

  # readme Task 6.2: lets `terraform destroy` remove a non-empty repo
  force_delete = true

  tags = { Name = "task-board" }
}

output "ecr_url" {
  description = "Push/pull URL for the application image"
  value       = aws_ecr_repository.app.repository_url
}
