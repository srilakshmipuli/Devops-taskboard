# =============================================================================
# BOOTSTRAP config: creates the S3 bucket that stores Terraform remote state.
#
# WHY THIS IS A SEPARATE CONFIG:
# The bucket cannot be created by the main configuration, because the main
# configuration must store ITS state inside this bucket — chicken-and-egg.
# This tiny config keeps its own state locally (the standard bootstrap
# pattern) and is run once, before `terraform init` on the main config.
#
# This is the readme's ONLY allowed exception to "everything via Terraform
# in the main config".
# =============================================================================

terraform {
  # >= 1.10 is required for S3-native state locking (use_lockfile = true)
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
}

# -----------------------------------------------------------------------------
# The state bucket
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "tfstate" {
  bucket        = var.bucket_name
  force_destroy = false # protect state: bucket must be emptied manually before deletion (final cleanup step)

  # S3 Object Lock capability can ONLY be enabled at bucket-creation time.
  # It supports the S3-native lockfile mechanism used by Terraform >= 1.10.
  object_lock_enabled = true

  tags = { Name = "terraform-state" }
}

# Requirement: bucket versioning enabled -> an earlier state can be recovered
resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Requirement: encryption enabled
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Requirement: public access blocked (all four switches)
resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Block ACLs entirely; objects belong to the bucket owner
resource "aws_s3_bucket_ownership_controls" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

output "bucket_name" {
  description = "Use this exact name in the main config's backend block"
  value       = aws_s3_bucket.tfstate.bucket
}

output "state_key" {
  value = "task-board/terraform.tfstate"
}
