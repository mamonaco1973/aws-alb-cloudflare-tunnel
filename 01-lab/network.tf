# ==============================================================================
# VPC
# ==============================================================================
#
# One public subnet and two private ones across two Availability Zones
# (an ALB, even an internal one, needs subnets in at least two):
#
#   public  - the NAT gateway, and nothing else. Nothing in this VPC
#             accepts a connection from the internet.
#   private - the internal ALB, the backend and the cloudflared connector,
#             none with a public IP. The NAT gateway is their only way
#             out: the connector's tunnel to Cloudflare, apt and SSM.
#
# One NAT gateway, in us-east-1a, keeps the cost down. Production would run
# one per Availability Zone.
# ==============================================================================

resource "aws_vpc" "lb_vpc" {
  cidr_block           = "10.0.1.0/24"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "alb-cft-vpc"
  }
}

resource "aws_internet_gateway" "lb_igw" {
  vpc_id = aws_vpc.lb_vpc.id

  tags = {
    Name = "alb-cft-igw"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lb_vpc.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lb_igw.id
  }

  tags = {
    Name = "alb-cft-public-rt"
  }
}

resource "aws_subnet" "public_a" {
  vpc_id                  = aws_vpc.lb_vpc.id
  cidr_block              = "10.0.1.0/26"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = false

  tags = {
    Name = "alb-cft-public-a"
  }
}

resource "aws_route_table_association" "public_a" {
  subnet_id      = aws_subnet.public_a.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  domain = "vpc"

  tags = {
    Name = "alb-cft-nat-eip"
  }

  depends_on = [aws_internet_gateway.lb_igw]
}

resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public_a.id

  tags = {
    Name = "alb-cft-nat"
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.lb_vpc.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }

  tags = {
    Name = "alb-cft-private-rt"
  }
}

resource "aws_subnet" "private_a" {
  vpc_id            = aws_vpc.lb_vpc.id
  cidr_block        = "10.0.1.128/26"
  availability_zone = "us-east-1a"

  tags = {
    Name = "alb-cft-private-a"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id            = aws_vpc.lb_vpc.id
  cidr_block        = "10.0.1.192/26"
  availability_zone = "us-east-1b"

  tags = {
    Name = "alb-cft-private-b"
  }
}

resource "aws_route_table_association" "private_a" {
  subnet_id      = aws_subnet.private_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_b" {
  subnet_id      = aws_subnet.private_b.id
  route_table_id = aws_route_table.private.id
}

# ==============================================================================
# SECURITY GROUPS
# ==============================================================================
#
#   connector  no inbound at all: cloudflared only dials out, to
#              Cloudflare over the NAT gateway
#   ALB        443, only from the connector's security group
#   backend    443, only from the ALB's security group
#
# No rule anywhere mentions 0.0.0.0/0 or Cloudflare's address ranges on
# the way in. Visitors reach the app only through the tunnel the connector
# opened, after Cloudflare Access has let them through.
#
# There is no SSH; administration goes through SSM Session Manager.
# ==============================================================================

resource "aws_security_group" "connector" {
  name        = "alb-cft-connector-sg"
  description = "cloudflared connector, outbound only"
  vpc_id      = aws_vpc.lb_vpc.id

  # cloudflared reaches Cloudflare on 7844 (QUIC/UDP, or TCP for
  # HTTP/2), the internal ALB on 443, and apt/SSM on 443.
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-cft-connector-sg"
  }
}

resource "aws_security_group" "alb" {
  name        = "alb-cft-alb-sg"
  description = "HTTPS to the internal ALB from the connector only"
  vpc_id      = aws_vpc.lb_vpc.id

  ingress {
    description     = "HTTPS from cloudflared"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.connector.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-cft-alb-sg"
  }
}

resource "aws_security_group" "backend" {
  name        = "alb-cft-backend-sg"
  description = "HTTPS from the ALB only"
  vpc_id      = aws_vpc.lb_vpc.id

  ingress {
    description     = "HTTPS from the ALB"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-cft-backend-sg"
  }
}
