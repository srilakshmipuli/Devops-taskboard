# =============================================================================
# Task 2.2 — Network: VPC, subnets, internet gateway, NAT gateway, routes
#
# Layout (all inside 10.0.0.0/16):
#   AZ-a:  public 10.0.0.0/24 | node 10.0.1.0/24 | db 10.0.10.0/24
#   AZ-b:                    | node 10.0.2.0/24 | db 10.0.11.0/24
#
# Why 2 AZs: EKS and RDS each REQUIRE subnets in at least 2 AZs.
# Why NAT:    nodes are in PRIVATE subnets — they need outbound internet
#             (pull images, join cluster) but nothing may connect INbound.
# Why db subnets have no route table: no internet route at all; they use the
#             VPC's default "main" route table, which we never add routes to.
# =============================================================================

# Which AZs exist in the region? (names differ per account, so never hardcode)
data "aws_availability_zones" "available" {
  state = "available"
}

# -----------------------------------------------------------------------------
# The VPC itself
# -----------------------------------------------------------------------------
resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr

  # Both required by EKS: internal DNS must resolve service names,
  # and RDS endpoints must be resolvable as hostnames from the Pods
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "task-board-vpc" }
}

# -----------------------------------------------------------------------------
# Internet Gateway — the VPC's door to the internet (used ONLY by the
# public subnet here; nodes and RDS never see it)
# -----------------------------------------------------------------------------
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "task-board-igw" }
}

# -----------------------------------------------------------------------------
# Public subnet (single, AZ-a) — exists to host the NAT gateway
# -----------------------------------------------------------------------------
resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = false # nothing launches here except NAT

  tags = { Name = "task-board-public" }
}

# -----------------------------------------------------------------------------
# Private subnets for EKS worker nodes — one per AZ
# -----------------------------------------------------------------------------
resource "aws_subnet" "node_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.1.0/24"
  availability_zone = data.aws_availability_zones.available.names[0]

  # EKS discovers these subnets for the node group via the cluster tag
  tags = {
    Name                              = "task-board-node-a"
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_subnet" "node_b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = data.aws_availability_zones.available.names[1]

  tags = {
    Name                              = "task-board-node-b"
    "kubernetes.io/cluster/${var.cluster_name}" = "shared"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# -----------------------------------------------------------------------------
# Private subnets for RDS — one per AZ. NO internet route (by design).
# -----------------------------------------------------------------------------
resource "aws_subnet" "db_a" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.10.0/24"
  availability_zone = data.aws_availability_zones.available.names[0]
  tags              = { Name = "task-board-db-a" }
}

resource "aws_subnet" "db_b" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.11.0/24"
  availability_zone = data.aws_availability_zones.available.names[1]
  tags              = { Name = "task-board-db-b" }
}

# -----------------------------------------------------------------------------
# NAT gateway: ONE, in the public subnet, with its own Elastic IP
# -----------------------------------------------------------------------------
resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "task-board-nat-eip" }
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public.id # must sit in a PUBLIC subnet
  tags          = { Name = "task-board-nat" }

  # NAT needs the IGW to exist first, else creation can race and fail
  depends_on = [aws_internet_gateway.main]
}

# -----------------------------------------------------------------------------
# Route tables
# -----------------------------------------------------------------------------
# Public: 0.0.0.0/0 -> Internet Gateway (the readme's first route requirement)
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "task-board-public-rt" }
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# Private nodes: 0.0.0.0/0 -> NAT gateway (the readme's second requirement)
resource "aws_route_table" "private_nodes" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "task-board-node-rt" }
}

resource "aws_route" "private_nat" {
  route_table_id         = aws_route_table.private_nodes.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.main.id
}

resource "aws_route_table_association" "node_a" {
  subnet_id      = aws_subnet.node_a.id
  route_table_id = aws_route_table.private_nodes.id
}

resource "aws_route_table_association" "node_b" {
  subnet_id      = aws_subnet.node_b.id
  route_table_id = aws_route_table.private_nodes.id
}

# db subnets: intentionally NOT associated with any route table here.
# They fall back to the VPC's default "main" table, which has no routes —
# exactly the readme requirement: "The database subnets need no internet route."
