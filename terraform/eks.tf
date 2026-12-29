# =============================================================================
# Task 2.3 — EKS cluster + managed node group
#
# Spec from readme: name task-board-eks, t3.medium, min 2 / desired 2 / max 3,
# add-ons: VPC CNI (+ NetworkPolicy ON), CoreDNS, kube-proxy, Metrics Server,
# public API endpoint acceptable.
# =============================================================================

# -----------------------------------------------------------------------------
# IAM: role the EKS CONTROL PLANE assumes (manages ENIs, LBs, ASGs for you)
# -----------------------------------------------------------------------------
resource "aws_iam_role" "cluster" {
  name = "${var.cluster_name}-cluster-role"

  # Trust policy: WHO can assume this role — only the EKS service
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# Lets the control plane manage ENIs/security groups for Pods (VPC CNI support)
resource "aws_iam_role_policy_attachment" "cluster_vpc_resource_controller" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSVPCResourceController"
}

# -----------------------------------------------------------------------------
# The cluster itself
# -----------------------------------------------------------------------------
resource "aws_eks_cluster" "main" {
  name     = var.cluster_name
  role_arn = aws_iam_role.cluster.arn
  version  = var.kubernetes_version

  vpc_config {
    # Control plane ENIs live in the node subnets (readme spec)
    subnet_ids = [aws_subnet.node_a.id, aws_subnet.node_b.id]

    endpoint_public_access  = true
    public_access_cidrs     = var.eks_endpoint_cidrs # restrict to your IP!
    endpoint_private_access = false
  }

  # Without this, kubectl gets 403 Forbidden even with admin IAM permissions:
  # it grants the identity that CREATES the cluster admin access to the
  # Kubernetes API (EKS >= 1.30 uses access entries instead of aws-auth).
  # Since provider 5.x this lives in access_config (not a top-level arg).
  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }

  depends_on = [
    aws_iam_role_policy_attachment.cluster_policy,
    aws_iam_role_policy_attachment.cluster_vpc_resource_controller,
  ]

  tags = { Name = var.cluster_name }
}

# -----------------------------------------------------------------------------
# Add-ons (readme requirement: all four)
# -----------------------------------------------------------------------------
# THE CRITICAL ONE — readme warns: the VPC CNI does NOT enforce
# NetworkPolicies by default. Without enableNetworkPolicy, Kubernetes accepts
# your NetworkPolicy manifests but blocks NOTHING (Task 4.5 would silently fail).
resource "aws_eks_addon" "vpc_cni" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "vpc-cni"
  resolve_conflicts_on_create = "OVERWRITE" # adopt AWS's default-installed add-on

  configuration_values = jsonencode({
    enableNetworkPolicy = "true"
  })

  depends_on = [aws_eks_cluster.main]
}

resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  depends_on                  = [aws_eks_addon.vpc_cni] # coredns needs CNI up
}

resource "aws_eks_addon" "kube_proxy" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "kube-proxy"
  resolve_conflicts_on_create = "OVERWRITE"
  depends_on                  = [aws_eks_cluster.main]
}

# Metrics Server — without it `kubectl top` and the HPA (Task 4.6) have no data
resource "aws_eks_addon" "metrics_server" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "metrics-server"
  resolve_conflicts_on_create = "OVERWRITE"
  depends_on                  = [aws_eks_cluster.main]
}

# -----------------------------------------------------------------------------
# IAM: role the WORKER NODES assume (join cluster, pull images, run CNI)
# -----------------------------------------------------------------------------
resource "aws_iam_role" "node" {
  name = "${var.cluster_name}-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Join & report to the cluster
resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

# Pod networking (VPC CNI ENI/IP management)
resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# THE readme's ECR requirement: "ECR read permission on the worker node IAM
# role" — this is what lets Pods pull our image WITHOUT any pull secret
resource "aws_iam_role_policy_attachment" "node_ecr" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# -----------------------------------------------------------------------------
# Managed node group — the EC2 machines (readme: t3.medium, 2/2/3)
# -----------------------------------------------------------------------------
resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${var.cluster_name}-nodes"
  node_role_arn   = aws_iam_role.node.arn

  subnet_ids = [aws_subnet.node_a.id, aws_subnet.node_b.id]

  scaling_config {
    min_size     = var.node_min_size
    desired_size = var.node_desired_size
    max_size     = var.node_max_size
  }

  instance_types = [var.node_instance_type]
  disk_size      = 20 # GB EBS per node

  capacity_type = "ON_DEMAND" # Spot would be cheaper but can be reclaimed mid-task

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_ecr,
  ]

  tags = { Name = "${var.cluster_name}-nodes" }
}
