# Variables for the BOOTSTRAP config (state bucket) — terraform-state/
#
# Convention used in this project: variables always live in variables.tf.
# Remember: ALL .tf files in one folder are merged into ONE configuration,
# so a variable name may appear only once per folder.

variable "region" {
  description = "AWS region for the Terraform state bucket"
  type        = string
  default     = "ap-south-1"
}

# Globally unique across ALL of AWS — change the suffix if the name is taken
variable "bucket_name" {
  description = "Name of the S3 bucket that stores Terraform remote state"
  type        = string
  default     = "task-board-tfstate-slp-9k2m"
}
