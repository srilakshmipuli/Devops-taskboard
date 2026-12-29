# =============================================================================
# MAIN Terraform config (Tasks 2.2 - 2.5: VPC, EKS, RDS, ECR)
# For Task 2.1 only the backend block matters — resources are added next.
# =============================================================================

terraform {
  required_version = ">= 1.10.0"

  # ---------------------------------------------------------------------------
  # Remote state (Task 2.1): state lives in S3, not on the laptop.
  # - use_lockfile = true  : S3-native state locking (Terraform >= 1.10),
  #                          prevents two concurrent `terraform apply` runs
  #                          from corrupting or racing each other's state
  # - encrypt = true       : encrypt the state file at rest
  # NOTE: backend values must be literals — no variables allowed here.
  # ---------------------------------------------------------------------------
  backend "s3" {
    bucket       = "task-board-tfstate-slp-9k2m"
    key          = "task-board/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region = var.region
}
