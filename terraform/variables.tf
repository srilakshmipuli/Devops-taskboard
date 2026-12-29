# All variables for the main config. Convention: nothing is hardcoded
# in resource files — names and sizes come from here (readme Task 2.5).

variable "region" {
  description = "AWS region for ALL resources (must match the state bucket's region)"
  type        = string
  default     = "ap-south-1"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC (readme spec: 10.0.0.0/16)"
  type        = string
  default     = "10.0.0.0/16"
}

variable "cluster_name" {
  description = "EKS cluster name (readme spec: task-board-eks)"
  type        = string
  default     = "task-board-eks"
}

variable "kubernetes_version" {
  description = "K8s version in EKS STANDARD support (1.36: standard until Aug 2027; 1.37 until Dec 2027. 1.34 and older now cost extended-support fees)"
  type        = string
  default     = "1.36"
}

variable "eks_endpoint_cidrs" {
  description = "CIDRs allowed to reach the EKS API. README: restrict to YOUR IP if possible, e.g. [\"203.0.113.5/32\"]. Find yours: (Invoke-RestMethod ifconfig.me)"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_instance_type" {
  description = "Worker node EC2 type. Readme spec is t3.medium, but this AWS Free-plan account can only launch free-tier-eligible types (verified via describe-instance-types); t3.small (2 vCPU / 2 GB) is the closest eligible match"
  type        = string
  default     = "t3.small"
}

variable "node_min_size" {
  description = "Node group minimum (readme spec: 2)"
  type        = number
  default     = 2
}

variable "node_desired_size" {
  description = "Node group desired (readme spec: 2)"
  type        = number
  default     = 2
}

variable "node_max_size" {
  description = "Node group maximum (readme spec: 3)"
  type        = number
  default     = 3
}

variable "db_instance_class" {
  description = "RDS instance class (readme spec: db.t3.micro or db.t4g.micro)"
  type        = string
  default     = "db.t4g.micro"
}

variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "taskboard"
}
